package cache

import (
	"bytes"
	"errors"
	"fmt"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"testing"
	"time"
)

func key(i int) Key { return KeyOf("m", strconv.Itoa(i), nil) }

func open(t *testing.T, path, model string) *SQLite {
	t.Helper()
	c, err := Open(path, model)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func TestAnswersPersistAcrossOpens(t *testing.T) {
	path := filepath.Join(t.TempDir(), "nested", "repo.db")
	c := open(t, path, "jev-1.13.0")
	if err := c.PutAnswers([]Answer{{key(1), 0.94}}); err != nil {
		t.Fatal(err)
	}
	if err := c.PutAnswers([]Answer{{key(1), 0.10}}); err != nil {
		t.Fatal(err)
	}
	c.Close()

	c = open(t, path, "jev-1.13.0")
	defer c.Close()
	got, err := c.Get([]Key{key(1), key(2)})
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 1 || got[key(1)] != 0.94 {
		t.Fatalf("got %v", got)
	}
}

func TestGetLooksUpManyKeysAtOnce(t *testing.T) {
	c := open(t, filepath.Join(t.TempDir(), "repo.db"), "m")
	defer c.Close()
	var keys []Key
	for i := range 5000 {
		keys = append(keys, key(i))
		if i%2 == 0 {
			if err := c.PutAnswers([]Answer{{key(i), float64(i) / 5000}}); err != nil {
				t.Fatal(err)
			}
		}
	}
	got, err := c.Get(keys)
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 2500 || got[key(4998)] != 4998.0/5000 {
		t.Fatalf("got %d hits", len(got))
	}
}

func TestCleanupDropsStaleAndOtherModelRowsOnceADay(t *testing.T) {
	path := filepath.Join(t.TempDir(), "repo.db")
	t0 := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	at := func(d time.Duration) { now = func() time.Time { return t0.Add(d) } }
	defer func() { now = time.Now }()
	day := 24 * time.Hour

	at(0)
	c := open(t, path, "A")
	c.PutAnswers([]Answer{{key(1), 0.1}})
	c.PutAnswers([]Answer{{key(2), 0.2}})
	c.Close()

	at(20 * day) // using key 2 keeps it fresh
	c = open(t, path, "A")
	c.Get([]Key{key(2)})
	c.Close()

	at(31 * day)
	c = open(t, path, "A")
	got, _ := c.Get([]Key{key(1), key(2)})
	c.Close()
	if _, ok := got[key(1)]; ok || len(got) != 1 {
		t.Fatalf("after 31 days unused key 1 should be gone, got %v", got)
	}

	at(31*day + time.Hour) // cleanup already ran today
	c = open(t, path, "B")
	got, _ = c.Get([]Key{key(2)})
	c.Close()
	if len(got) != 1 {
		t.Fatal("cleanup should run at most once a day")
	}

	at(32*day + 2*time.Hour)
	c = open(t, path, "B")
	got, _ = c.Get([]Key{key(2)})
	c.Close()
	if len(got) != 0 {
		t.Fatal("rows from other model versions should be dropped")
	}
}

func TestPathAndClear(t *testing.T) {
	dir := t.TempDir()
	a, b := Path(dir, "/src/one"), Path(dir, "/src/two")
	if a == b || a != Path(dir, "/src/one") || filepath.Dir(a) != dir {
		t.Fatalf("paths %s %s", a, b)
	}
	c := open(t, a, "m")
	c.PutAnswers([]Answer{{key(1), 0.5}})
	c.Close()
	if err := Clear(a); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(a); !os.IsNotExist(err) {
		t.Fatalf("database still there: %v", err)
	}
	if err := Clear(a); err != nil {
		t.Fatalf("clearing a missing cache is fine: %v", err)
	}
}

// TestHelperWriter is run as a child process by TestSeveralProcessesShareOneDatabase.
func TestHelperWriter(t *testing.T) {
	path := os.Getenv("JINTER_CACHE_HELPER_DB")
	if path == "" {
		t.Skip("helper process only")
	}
	id, _ := strconv.Atoi(os.Getenv("JINTER_CACHE_HELPER_ID"))
	c := open(t, path, "m")
	defer c.Close()
	for i := range 300 {
		k := id*1000 + i
		if i < 100 {
			k = i // shared by every process
		}
		if err := c.PutAnswers([]Answer{{key(k), float64(k)}}); err != nil {
			t.Fatal(err)
		}
		if _, err := c.Get([]Key{key(k)}); err != nil {
			t.Fatal(err)
		}
	}
}

func TestSeveralProcessesShareOneDatabase(t *testing.T) {
	path := filepath.Join(t.TempDir(), "repo.db")
	const procs = 6
	cmds := make([]*exec.Cmd, procs)
	for p := range procs {
		cmd := exec.Command(os.Args[0], "-test.run=^TestHelperWriter$", "-test.count=1")
		cmd.Env = append(os.Environ(), "JINTER_CACHE_HELPER_DB="+path, fmt.Sprintf("JINTER_CACHE_HELPER_ID=%d", p+1))
		var out bytes.Buffer
		cmd.Stdout, cmd.Stderr = &out, &out
		if err := cmd.Start(); err != nil {
			t.Fatal(err)
		}
		cmds[p] = cmd
	}
	for p, cmd := range cmds {
		if err := cmd.Wait(); err != nil {
			t.Fatalf("process %d: %v\n%s", p+1, err, cmd.Stdout)
		}
	}

	c := open(t, path, "m")
	defer c.Close()
	var keys []Key
	for i := range 100 {
		keys = append(keys, key(i))
	}
	for p := 1; p <= procs; p++ {
		for i := 100; i < 300; i++ {
			keys = append(keys, key(p*1000+i))
		}
	}
	got, err := c.Get(keys)
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != len(keys) {
		t.Fatalf("want %d answers, got %d", len(keys), len(got))
	}
}

func TestChunkLayoutsPersistAndAgeOut(t *testing.T) {
	path := filepath.Join(t.TempDir(), "repo.db")
	t0 := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	at := func(d time.Duration) { now = func() time.Time { return t0.Add(d) } }
	defer func() { now = time.Now }()
	day := 24 * time.Hour

	at(0)
	c := open(t, path, "m")
	if err := c.PutChunks(map[Key][]byte{key(1): []byte("one"), key(2): []byte("two")}); err != nil {
		t.Fatal(err)
	}
	if err := c.PutChunks(map[Key][]byte{key(1): []byte("other")}); err != nil {
		t.Fatal(err)
	}
	c.Close()

	at(20 * day)
	c = open(t, path, "other-model") // layouts don't depend on the model
	got, err := c.GetChunks([]Key{key(1), key(3)})
	c.Close()
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 1 || string(got[key(1)]) != "one" {
		t.Fatalf("got %q", got)
	}

	at(31 * day)
	c = open(t, path, "m")
	defer c.Close()
	got, _ = c.GetChunks([]Key{key(1), key(2)})
	if len(got) != 1 || got[key(2)] != nil {
		t.Fatalf("after 31 days only the layout used on day 20 should be left, got %q", got)
	}
}

// TestPathsWithURICharacters checks that Open uses the file it's given
// when the path holds characters SQLite's URI filenames treat specially.
func TestPathsWithURICharacters(t *testing.T) {
	for _, name := range []string{"a?b", "a#b", "a%41b", "a b"} {
		path := filepath.Join(t.TempDir(), name, "repo.db")
		c, err := Open(path, "m")
		if err != nil {
			t.Errorf("%s: %v", name, err)
			continue
		}
		err = c.PutAnswers([]Answer{{key(1), 0.5}})
		c.Close()
		if err != nil {
			t.Errorf("%s: %v", name, err)
		}
		if _, err := os.Stat(path); err != nil {
			t.Errorf("%s: database not where asked: %v", name, err)
		}
	}
}

// TestGetRefreshesRowsInEveryBatch looks up more keys than one batch
// holds, with duplicates, and checks every row found is kept fresh.
func TestGetRefreshesRowsInEveryBatch(t *testing.T) {
	path := filepath.Join(t.TempDir(), "repo.db")
	t0 := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	at := func(d time.Duration) { now = func() time.Time { return t0.Add(d) } }
	defer func() { now = time.Now }()
	day := 24 * time.Hour
	const n = 2*lookupBatch + 7

	at(0)
	c := open(t, path, "m")
	var keys []Key
	layouts := map[Key][]byte{}
	for i := range n {
		keys = append(keys, key(i), key(i)) // each twice
		layouts[key(i)] = []byte(strconv.Itoa(i))
		if err := c.PutAnswers([]Answer{{key(i), float64(i)}}); err != nil {
			t.Fatal(err)
		}
	}
	if err := c.PutChunks(layouts); err != nil {
		t.Fatal(err)
	}
	c.Close()

	at(20 * day)
	c = open(t, path, "m")
	answers, err := c.Get(append(keys, key(n))) // key n was never saved
	if err != nil || len(answers) != n || answers[key(n-1)] != n-1 {
		t.Fatalf("got %d answers, %v", len(answers), err)
	}
	got, err := c.GetChunks(keys)
	if err != nil || len(got) != n || string(got[key(n-1)]) != strconv.Itoa(n-1) {
		t.Fatalf("got %d layouts, %v", len(got), err)
	}
	c.Close()

	at(31 * day) // cleanup keeps what was used on day 20
	c = open(t, path, "m")
	defer c.Close()
	if answers, _ := c.Get(keys); len(answers) != n {
		t.Fatalf("%d of %d answers survived", len(answers), n)
	}
	if got, _ := c.GetChunks(keys); len(got) != n {
		t.Fatalf("%d of %d layouts survived", len(got), n)
	}
	if got, err := c.Get(nil); err != nil || got == nil || len(got) != 0 {
		t.Fatalf("no keys: got %v, %v", got, err)
	}
}

// TestPutAnswersSavesACallInOneGo saves a batch holding a repeated key and
// a key already stored: the stored answer and its last_used stay, as they
// did when answers were saved one at a time, and new rows get last_used now.
func TestPutAnswersSavesACallInOneGo(t *testing.T) {
	t0 := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	at := func(d time.Duration) { now = func() time.Time { return t0.Add(d) } }
	defer func() { now = time.Now }()

	at(0)
	c := open(t, filepath.Join(t.TempDir(), "repo.db"), "m")
	defer c.Close()
	mem := NewMemory()
	for _, s := range []Cache{c, mem} {
		if err := s.PutAnswers([]Answer{{key(1), 0.1}}); err != nil {
			t.Fatal(err)
		}
		if err := s.PutAnswers(nil); err != nil {
			t.Fatal(err)
		}
	}
	at(time.Hour)
	batch := []Answer{{key(2), 0.2}, {key(1), 0.9}, {key(3), 0.3}, {key(2), 0.2}}
	for _, s := range []Cache{c, mem} {
		if err := s.PutAnswers(batch); err != nil {
			t.Fatalf("%T: %v", s, err)
		}
		got, err := s.Get([]Key{key(1), key(2), key(3)})
		if err != nil {
			t.Fatal(err)
		}
		if want := map[Key]float64{key(1): 0.1, key(2): 0.2, key(3): 0.3}; !maps.Equal(got, want) {
			t.Fatalf("%T: got %v, want %v", s, got, want)
		}
	}
	for k, want := range map[Key]time.Duration{key(1): 0, key(2): time.Hour, key(3): time.Hour} {
		used, err := c.queryLastUsed(k)
		if err != nil {
			t.Fatal(err)
		}
		if used != t0.Add(want).Unix() {
			t.Errorf("last_used is %v, want %v", time.Unix(used, 0).Sub(t0), want)
		}
	}
}

func TestGetIntoMatchesGet(t *testing.T) {
	c := open(t, filepath.Join(t.TempDir(), "repo.db"), "m")
	defer c.Close()
	mem := NewMemory()
	var batch []Answer
	for i := range 600 {
		if i%2 == 0 {
			batch = append(batch, Answer{Key: key(i), Noul: float64(i) / 600})
		}
	}
	if err := c.PutAnswers(batch); err != nil {
		t.Fatal(err)
	}
	if err := mem.PutAnswers(batch); err != nil {
		t.Fatal(err)
	}
	// Include duplicates and misses in unsorted order.
	var keys []Key
	for i := 599; i >= 0; i-- {
		keys = append(keys, key(i))
		if i%7 == 0 {
			keys = append(keys, key(i))
		}
	}
	for _, store := range []DirectGetter{c, mem} {
		vals := make([]float64, len(keys))
		found := make([]bool, len(keys))
		if err := store.GetInto(keys, vals, found); err != nil {
			t.Fatalf("%T: %v", store, err)
		}
		want, err := store.(Cache).Get(keys)
		if err != nil {
			t.Fatal(err)
		}
		for i, k := range keys {
			v, ok := want[k]
			if found[i] != ok || (ok && vals[i] != v) {
				t.Fatalf("%T idx %d: got (%v, %v), want (%v, %v)", store, i, vals[i], found[i], v, ok)
			}
		}
	}
}

func TestAFailedTouchKeepsWhatWasRead(t *testing.T) {
	path := filepath.Join(t.TempDir(), "repo.db")
	t0 := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	at := func(d time.Duration) { now = func() time.Time { return t0.Add(d) } }
	defer func() { now = time.Now }()
	defer func(old int32) { busyTimeoutMS = old }(busyTimeoutMS)
	busyTimeoutMS = 100

	at(0)
	c := open(t, path, "m")
	defer c.Close()
	k := key(1)
	if err := c.PutAnswers([]Answer{{k, 0.5}}); err != nil {
		t.Fatal(err)
	}
	if err := c.PutChunks(map[Key][]byte{k: []byte("layout")}); err != nil {
		t.Fatal(err)
	}

	// Another process holds the write lock, so refreshing last_used fails.
	other := open(t, path, "m")
	defer other.Close()
	if err := other.execSQL("BEGIN IMMEDIATE"); err != nil {
		t.Fatal(err)
	}
	defer other.execSQL("ROLLBACK")

	at(3 * touchAfter) // the rows are due a touch
	got, err := c.Get([]Key{k})
	if err != nil || got[k] != 0.5 {
		t.Fatalf("Get = %v, %v; want the cached 0.5 despite the failed touch", got, err)
	}
	vals, found := make([]float64, 1), make([]bool, 1)
	if err := c.GetInto([]Key{k}, vals, found); err != nil || !found[0] || vals[0] != 0.5 {
		t.Fatalf("GetInto = %v %v, %v", vals, found, err)
	}
	layouts, err := c.GetChunks([]Key{k})
	if err != nil || string(layouts[k]) != "layout" {
		t.Fatalf("GetChunks = %q, %v", layouts, err)
	}
}

func TestCallsAfterCloseFail(t *testing.T) {
	c := open(t, filepath.Join(t.TempDir(), "repo.db"), "m")
	if err := c.PutAnswers([]Answer{{key(1), 0.5}}); err != nil {
		t.Fatal(err)
	}
	if err := c.Close(); err != nil {
		t.Fatal(err)
	}
	if err := c.Close(); err != nil {
		t.Fatalf("a second Close: %v", err)
	}
	k := []Key{key(1)}
	if _, err := c.Get(k); !errors.Is(err, ErrClosed) {
		t.Errorf("Get after Close: %v", err)
	}
	if err := c.GetInto(k, make([]float64, 1), make([]bool, 1)); !errors.Is(err, ErrClosed) {
		t.Errorf("GetInto after Close: %v", err)
	}
	if _, err := c.GetChunks(k); !errors.Is(err, ErrClosed) {
		t.Errorf("GetChunks after Close: %v", err)
	}
	if err := c.PutAnswers([]Answer{{key(2), 0.1}}); !errors.Is(err, ErrClosed) {
		t.Errorf("PutAnswers after Close: %v", err)
	}
	if err := c.PutChunks(map[Key][]byte{key(2): nil}); !errors.Is(err, ErrClosed) {
		t.Errorf("PutChunks after Close: %v", err)
	}
}
