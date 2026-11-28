package chunk

import (
	"context"
	"fmt"
	"sync"
	"time"

	"github.com/K1erans/jinter/parse"
)

// Router is the router o.Parsers describes, or parse.Default() (which
// JINTER_PARSER sets) when it is empty. It fails when o.Parsers can't be
// used; Split then falls back to parse.Default().
func (o Options) Router() (*parse.Router, error) {
	if o.Parsers == "" {
		return parse.Default(), nil
	}
	if r, ok := routers.Load(o.Parsers); ok {
		return r.(*parse.Router), nil
	}
	r, err := parse.NewRouter(o.Parsers)
	if err != nil {
		return nil, fmt.Errorf("chunk: Options.Parsers: %w", err)
	}
	routers.Store(o.Parsers, r)
	return r, nil
}

var routers sync.Map // Options.Parsers → *parse.Router

func (o Options) router() *parse.Router {
	r, err := o.Router()
	if err != nil {
		return parse.Default()
	}
	return r
}

// String writes o as %+v would without Parsers, adding the routing only
// when some language leaves gotreesitter, so the default options print as
// they did before Parsers existed. search hashes this into its layout keys:
// layouts cached under the default routing stay valid, and each other
// routing gets its own.
func (o Options) String() string {
	s := fmt.Sprintf("{MinLines:%d MaxLines:%d MaxBytes:%d ParseTimeout:%v", o.MinLines, o.MaxLines, o.MaxBytes, o.ParseTimeout)
	if r := o.router().String(); r != "" {
		s += " Parsers:" + r
	}
	return s + "}"
}

// goParserFirst says whether Split reads Go files with go/parser before
// tree-sitter. It does unless Go is routed to tsasm: tsasm parses a whole
// Go file faster than go/parser and the tree-sitter pass it leads to
// (20-35% faster chunking on Go's own source with 20 workers), at the cost of
// splitting the rare valid Go that tree-sitter rejects as plain text.
func (o Options) goParserFirst() bool { return o.router().For("go").Name() != "tsasm" }

// parseFile parses src with the backend o routes filename's language to.
// It fails, and Split falls back to the plain splitter, when there is no
// grammar, the parse stops early or times out, or the tree holds syntax
// errors.
func (o Options) parseFile(filename string, src []byte) (*parse.Tree, bool) {
	t, err := o.parseFileStrict(filename, src)
	return t, err == nil
}

// parseFileStrict is parseFile with the reason there is no tree. For Swift
// files on gotreesitter it parses declarations one at a time first so a
// broken file fails quickly (see swiftUnits).
func (o Options) parseFileStrict(filename string, src []byte) (*parse.Tree, error) {
	lang := parse.Detect(filename)
	if lang == "" {
		return nil, fmt.Errorf("%s: %w", filename, parse.ErrUnsupported)
	}
	r := o.router()
	if lang == "swift" && r.For(lang).Name() == "gotreesitter" {
		// See swiftUnits: a unit that fails means the whole file fails.
		units, sl := swiftUnits(src)
		for _, u := range units {
			t, err := parseWhole(r, lang, u.text(src), o.ParseTimeout)
			if err != nil {
				return nil, fmt.Errorf("lines %d-%d on their own: %w", sl.row(u.lo)+1, sl.row(u.hi-1)+1, err)
			}
			t.Release()
		}
	}
	return parseWhole(r, lang, src, o.ParseTimeout)
}

// parseWhole parses src as lang with r and rejects trees with syntax errors.
func parseWhole(r *parse.Router, lang string, src []byte, timeout time.Duration) (*parse.Tree, error) {
	t, err := r.Parse(context.Background(), lang, src, timeout)
	if err != nil {
		return nil, err
	}
	if t.Root().HasError() {
		t.Release()
		return nil, parse.ErrSyntax
	}
	return t, nil
}

// hasNamedChild reports whether n has a named child.
func hasNamedChild(n parse.Node) bool {
	for i := range n.ChildCount() {
		if n.Child(i).IsNamed() {
			return true
		}
	}
	return false
}
