package fulltext

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/blevesearch/bleve/v2"
	"go.etcd.io/bbolt"
)

// An index is a bbolt file underneath, which one process can hold open
// for writing (an exclusive lock) or several for reading (a shared one),
// never both. Another Vim's copy of this plugin is such a process, so
// this package holds an index only while it uses it: open for reading
// when it searches, for writing when it writes, and closed once it has
// been idle for a moment (idleRead, idleWrite). A long indexing run
// therefore holds the write lock only while each batch goes in, not
// while it fetches the next one from the server, and a finder in
// another Vim can search in between.

// Store manages one bleve index per account, each opened on use (see
// acquire) and closed again once idle, or by Close.
type Store struct {
	// mu guards entries, baseDir and openFailed -- never held while an
	// index is being opened, which may wait on another process's lock:
	// that wait is per account, under its entry's own mu.
	mu      sync.Mutex
	entries map[string]*entry
	// baseDir is where every account's index lives, {baseDir}/{account}/
	// bleve.index (see SetBaseDir); picking a default (e.g. falling back
	// to the user's cache dir when the caller never sets this) is not
	// this package's own concern -- see index_dir in goda_himalaya#config(),
	// which always sends one.
	baseDir string
	// openFailed remembers a recent failure to open an account's index
	// for reading (see openFailureWindow), so a search can fail fast
	// instead of waiting openTimeout out again on every keystroke in
	// the meantime -- cleared on that account's own next success, or
	// outright by SetBaseDir (a new base directory invalidates whatever
	// reason the old one failed for).
	openFailed map[string]openFailure
	// now is time.Now, overridable by tests so they never need an
	// actual time.Sleep to exercise openFailureWindow's own boundary.
	now func() time.Time
	// idleRead and idleWrite are how long an index opened for reading,
	// or writing, stays open unused before it is closed. Fields, not
	// constants, so tests can shorten them.
	idleRead, idleWrite time.Duration

	progressMu sync.Mutex
	progress   map[string]Status

	// contacts are the address books Contacts answers from.
	contacts contacts

	// syncedMu serializes updates of the synced-mailbox list, one
	// read-modify-write of one internal key that two syncs of one
	// account's mailboxes would otherwise race on.
	syncedMu sync.Mutex
}

// entry is one account's index, as far as it is open.
type entry struct {
	mu   sync.Mutex
	cond *sync.Cond // signalled whenever users drops
	idx  bleve.Index
	// writable is whether idx was opened for writing; one opened for
	// reading must be closed and opened again to write.
	writable bool
	// users is how many acquire calls have not released yet: idx is
	// never closed under one.
	users int
	// gen counts releases, so an idle close scheduled by an earlier one
	// can tell the index has been used since and leave it open.
	gen int
}

// openFailure remembers one account's failed open for reading (never a
// baseDir/account-name validation error -- see acquire), so a second
// Vim's worth of searches against an account some other process holds
// the write lock on does not pay openTimeout's own wait on every one.
type openFailure struct {
	err   error
	until time.Time
}

// openTimeout bounds how long opening an index for reading waits for
// another process (e.g. a second Vim's copy of this plugin) to release
// its write lock. Short, not generous: it sits in a search's own
// keystroke-to-keystroke budget, and openFailureWindow below (not a
// long wait here) is what keeps repeated searches from each paying it
// out in full one after another.
const openTimeout = 250 * time.Millisecond

// writeOpenTimeout bounds how long opening an index for writing waits
// for other processes to let go of it. Writes run in the background,
// and a reader elsewhere closes its index once idle (idleRead), so this
// can afford to wait that long and some.
const writeOpenTimeout = 15 * time.Second

// openFailureWindow bounds how long acquire keeps failing fast for
// reading with a remembered error instead of trying again. Long enough
// that a live full-text search (one call per keystroke) does not pay
// openTimeout out again and again while another process keeps writing;
// short enough that the next search recovers soon after it stops.
const openFailureWindow = 30 * time.Second

// Defaults for Store.idleRead and Store.idleWrite. Reading longer:
// searches come in bursts (one per keystroke), and a held read lock
// only delays another process's writes, which wait (writeOpenTimeout);
// a held write lock fails another process's searches.
const (
	defaultIdleRead  = 10 * time.Second
	defaultIdleWrite = 2 * time.Second
)

// NewStore returns an empty Store; indexes are opened on first use.
func NewStore() *Store {
	return &Store{entries: map[string]*entry{}, progress: map[string]Status{},
		openFailed: map[string]openFailure{}, now: time.Now,
		idleRead: defaultIdleRead, idleWrite: defaultIdleWrite}
}

// SetBaseDir sets where every account's index lives from here on:
// {dir}/{account}/bleve.index. See index_dir in goda_himalaya#config(),
// which resends this on every call. An index already open keeps its old
// place until it is next closed (idle, or Close), so set this before
// indexes are used. Also clears every remembered openFailed entry:
// whatever base directory they failed against is no longer the one in
// effect. A directory other than the one before drops the address books
// too (dropContacts): they were read from its indexes.
func (s *Store) SetBaseDir(dir string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	changed := s.baseDir != dir
	s.baseDir = dir
	s.openFailed = map[string]openFailure{}
	if changed {
		s.dropContacts()
	}
}

func indexDir(base, account string) string {
	return filepath.Join(base, account, "bleve.index")
}

// validAccountDirName reports whether account is safe to use as a
// single path component under baseDir: non-empty, not "." or "..",
// and free of any path separator (checking for "\" too even outside
// Windows, so a name valid on one platform does not quietly misbehave
// on another) or NUL. Rejected outright rather than sanitized (e.g.
// filepath.Base, which maps ".."/"a/.." back to ".." itself, not a
// safe name) -- account names are user/config-chosen, not from mail
// content, so a reject here means a config mistake, not an attack;
// rejecting keeps distinct bad names from silently colliding onto the
// same directory the way escaping them could.
func validAccountDirName(account string) bool {
	if account == "" || account == "." || account == ".." {
		return false
	}
	return !strings.ContainsAny(account, "/\\\x00")
}

// HasIndex reports whether account has an index: whether anything was
// ever indexed for it.
func (s *Store) HasIndex(account string) bool {
	s.mu.Lock()
	base := s.baseDir
	s.mu.Unlock()
	if base == "" || !filepath.IsAbs(base) || !validAccountDirName(account) {
		return false
	}
	_, err := os.Stat(indexDir(base, account))
	return err == nil
}

// errNoIndex is acquire's answer, for reading, about an account with no
// index yet: every reader takes it as an empty index.
var errNoIndex = errors.New("no full-text index yet")

// acquire returns account's index, opened for writing if {write} (one
// already open for writing serves reads too), and the release func the
// caller must call once done with it: the index stays open while anyone
// holds it, and is closed once idle after the last release.
func (s *Store) acquire(account string, write bool) (bleve.Index, func(), error) {
	s.mu.Lock()
	// baseDir empty (SetBaseDir never called this process) or relative
	// both resolve against the Go process's own current directory: the
	// caller (goda_himalaya#config(), resent on every plugin (re)start)
	// always sends an absolute one, but a caller that has not yet, or
	// ever, must not silently scatter an index into wherever this
	// process happened to be started from. Never remembered in
	// openFailed: a config mistake like this should start working again
	// the moment it is fixed.
	if s.baseDir == "" || !filepath.IsAbs(s.baseDir) {
		base := s.baseDir
		s.mu.Unlock()
		return nil, nil, fmt.Errorf("the full-text index has no base directory configured yet (got %q): see goda_himalaya#config()", base)
	}
	if !validAccountDirName(account) {
		s.mu.Unlock()
		return nil, nil, fmt.Errorf("the full-text index refuses this account name: %q", account)
	}
	e, ok := s.entries[account]
	if !ok {
		e = &entry{}
		e.cond = sync.NewCond(&e.mu)
		s.entries[account] = e
	}
	path := indexDir(s.baseDir, account)
	s.mu.Unlock()

	e.mu.Lock()
	defer e.mu.Unlock()
	for e.idx != nil && write && !e.writable && e.users > 0 {
		// Open for reading, and in use: wait for it to be free to
		// reopen for writing.
		e.cond.Wait()
	}
	if e.idx == nil || (write && !e.writable) {
		if e.idx != nil {
			e.idx.Close()
			e.idx = nil
		}
		if !write {
			if err := s.recentFailure(account); err != nil {
				return nil, nil, err
			}
			// Reading never creates an index: an account nothing was
			// ever indexed for (a message merely read, a finder opened
			// on it) stays without one, and out of Accounts.
			if _, err := os.Stat(path); errors.Is(err, fs.ErrNotExist) {
				return nil, nil, errNoIndex
			}
		}
		timeout := openTimeout
		if write {
			timeout = writeOpenTimeout
		}
		idx, err := openOrCreate(path, write, timeout)
		if err != nil {
			if errors.Is(err, bbolt.ErrTimeout) {
				err = fmt.Errorf("another process (another Vim's copy of this plugin?) is holding the full-text index for %q open", account)
			} else {
				err = fmt.Errorf("opening the full-text index for %q: %w", account, err)
			}
			if !write {
				s.rememberFailure(account, err)
			}
			return nil, nil, err
		}
		s.forgetFailure(account)
		e.idx, e.writable = idx, write
	}
	e.users++
	idx := e.idx
	var once sync.Once
	return idx, func() { once.Do(func() { s.release(e) }) }, nil
}

// release ends one acquire's use of e, and schedules closing e's index
// once it has been idle long enough.
func (s *Store) release(e *entry) {
	e.mu.Lock()
	defer e.mu.Unlock()
	e.users--
	e.gen++
	e.cond.Broadcast()
	if e.users > 0 {
		return
	}
	gen := e.gen
	idle := s.idleRead
	if e.writable {
		idle = s.idleWrite
	}
	time.AfterFunc(idle, func() {
		e.mu.Lock()
		defer e.mu.Unlock()
		if e.gen == gen && e.users == 0 && e.idx != nil {
			e.idx.Close()
			e.idx = nil
		}
	})
}

func (s *Store) recentFailure(account string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if fail, ok := s.openFailed[account]; ok && s.now().Before(fail.until) {
		return fail.err
	}
	return nil
}

func (s *Store) rememberFailure(account string, err error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.openFailed[account] = openFailure{err: err, until: s.now().Add(openFailureWindow)}
}

func (s *Store) forgetFailure(account string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.openFailed, account)
}

// isOpen reports whether account's index is open right now, and for
// writing (for tests).
func (s *Store) isOpen(account string) (open, writable bool) {
	s.mu.Lock()
	e := s.entries[account]
	s.mu.Unlock()
	if e == nil {
		return false, false
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.idx != nil, e.writable
}

// Close closes every index open now. One still held by an acquire is
// closed all the same: Close is for shutting the process down.
func (s *Store) Close() error {
	s.mu.Lock()
	entries := make(map[string]*entry, len(s.entries))
	for k, v := range s.entries {
		entries[k] = v
	}
	s.mu.Unlock()
	var errs []error
	for account, e := range entries {
		e.mu.Lock()
		if e.idx != nil {
			if err := e.idx.Close(); err != nil {
				errs = append(errs, fmt.Errorf("closing the full-text index for %q: %w", account, err))
			}
			e.idx = nil
		}
		e.mu.Unlock()
	}
	return errors.Join(errs...)
}

// openOrCreate opens the index at path, for writing or for reading only,
// waiting up to timeout for another process's lock. One that does not
// exist yet is created with indexMapping; one made with another
// schemaVersion (see there) is removed and created again from nothing: a
// stale index cannot answer this version's queries, and everything in
// it can be fetched again.
func openOrCreate(path string, write bool, timeout time.Duration) (bleve.Index, error) {
	return openOrCreateOnce(path, write, timeout, true)
}

func openOrCreateOnce(path string, write bool, timeout time.Duration, mayCreate bool) (bleve.Index, error) {
	idx, err := bleve.OpenUsing(path, map[string]any{
		"bolt_timeout": timeout.String(),
		"read_only":    !write,
	})
	switch {
	case err == nil:
		v, verr := idx.GetInternal(schemaKey)
		if verr == nil && string(v) == schemaVersion {
			return idx, nil
		}
		idx.Close()
		if verr != nil {
			return nil, fmt.Errorf("reading the full-text index's schema version: %w", verr)
		}
		if !mayCreate {
			return nil, fmt.Errorf("the full-text index just created at %s has no schema version", path)
		}
		if err := os.RemoveAll(path); err != nil {
			return nil, fmt.Errorf("removing an outdated full-text index: %w", err)
		}
	case !errors.Is(err, bleve.ErrorIndexPathDoesNotExist) || !mayCreate:
		return nil, err
	}
	if err := create(path); err != nil {
		return nil, err
	}
	return openOrCreateOnce(path, write, timeout, false)
}

// create makes a new, empty index at path, stamped with schemaVersion.
func create(path string) error {
	// 0700: the index holds message bodies.
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return fmt.Errorf("creating %s: %w", filepath.Dir(path), err)
	}
	m, err := indexMapping()
	if err != nil {
		return err
	}
	idx, err := bleve.New(path, m)
	if err != nil {
		return err
	}
	if err := idx.SetInternal(schemaKey, []byte(schemaVersion)); err != nil {
		idx.Close()
		return err
	}
	return idx.Close()
}
