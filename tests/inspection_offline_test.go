package tests

import (
	"encoding/json"
	"os"
	"path"
	"strings"
	"testing"

	"github.com/yuchanns/moelua"
	"github.com/yuchanns/moelua/vm"
)

type inspectResult struct {
	Available  bool        `json:"available"`
	Version    *string     `json:"version"`
	Models     []modelInfo `json:"models"`
	Skills     []skillInfo `json:"skills"`
	MCPServers []mcpInfo   `json:"mcp_servers"`
	Error      *string     `json:"error"`
}

type modelInfo struct {
	ID      string   `json:"id"`
	Name    string   `json:"name"`
	Efforts []string `json:"efforts"`
}

type skillInfo struct {
	Name        string `json:"name"`
	Description string `json:"description"`
	Source      string `json:"source"`
}

type mcpInfo struct {
	Name       string    `json:"name"`
	Connection *string   `json:"connection"`
	Tools      []mcpTool `json:"tools"`
}

type mcpTool struct {
	Name        string `json:"name"`
	Description string `json:"description"`
}

type cliSpec struct {
	code    int64
	stdout  string
	stderr  string
	errCode string
	errMsg  string
	yields  int // cooperative scheduler ticks before returning
}

type cliCall struct {
	args      []string
	timeoutMS int64
}

func runInspectLua(t *testing.T, timeoutMS int64, fsDirs map[string][]string, fsFiles map[string]string, handlers map[string]cliSpec) (inspectResult, []cliCall, int) {
	t.Helper()

	var calls []cliCall
	var inFlight, maxInFlight int
	var nowMS int64 = 1000

	s := moelua.New(
		moelua.WithLibs(moelua.LibSafe|moelua.LibPackageSafe),
		moelua.WithFS(os.DirFS("..")),
	)
	defer s.Close()

	var nullSentinel moelua.Value
	const arrayMTName = "bcn.json.array"

	var goToLua func(cur *moelua.State, v any) moelua.Value
	goToLua = func(cur *moelua.State, v any) moelua.Value {
		switch x := v.(type) {
		case nil:
			return nullSentinel
		case bool:
			return moelua.Bool(x)
		case float64:
			if float64(int64(x)) == x {
				return moelua.Int(int64(x))
			}
			return moelua.Float(x)
		case string:
			return cur.String(x)
		case []any:
			tbl := cur.NewTable(len(x), 0)
			for i, item := range x {
				_ = tbl.SetInt(int64(i+1), goToLua(cur, item))
			}
			return tbl.Value()
		case map[string]any:
			tbl := cur.NewTable(0, len(x))
			for k, item := range x {
				_ = tbl.SetString(k, goToLua(cur, item))
			}
			return tbl.Value()
		default:
			return moelua.Nil()
		}
	}

	var luaToGo func(cur *moelua.State, v moelua.Value) any
	luaToGo = func(cur *moelua.State, v moelua.Value) any {
		if v.IsNil() || cur.RawEqual(v, nullSentinel) {
			return nil
		}
		if v.IsBool() {
			return v.IsTrue()
		}
		if i, ok := v.ToInt(); ok {
			return i
		}
		if f, ok := v.ToFloat(); ok {
			return f
		}
		if str, ok := cur.ToString(v); ok {
			return str
		}
		if tbl := cur.TableOf(v); tbl != nil {
			arrayMT := cur.GetMetatableByName(arrayMTName)
			if mt := tbl.Metatable(); mt != nil && arrayMT != nil && cur.RawEqual(mt.Value(), arrayMT.Value()) {
				n := int(tbl.Len())
				arr := make([]any, 0, n)
				for i := 1; i <= n; i++ {
					arr = append(arr, luaToGo(cur, tbl.GetInt(int64(i))))
				}
				return arr
			}
			m := map[string]any{}
			_ = tbl.ForEach(func(k, val moelua.Value) error {
				ks, _ := cur.ToString(k)
				m[ks] = luaToGo(cur, val)
				return nil
			})
			return m
		}
		return nil
	}

	if err := s.Preload("bcn", func(st *moelua.State, _ []moelua.Value) ([]moelua.Value, error) {
		mod := st.NewTable(0, 12)
		nullSentinel = st.NewTable(0, 0).Value()
		_, _ = st.NewMetatable(arrayMTName)

		jsonMod := st.NewTable(0, 5)
		_ = jsonMod.SetString("null", nullSentinel)
		_ = jsonMod.SetString("array", st.NewFunc1("bcn.json.array", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			var tbl *moelua.Table
			if len(args) > 0 {
				tbl = cur.TableOf(args[0])
			}
			if tbl == nil {
				tbl = cur.NewTable(0, 0)
			}
			_ = tbl.SetMetatable(cur.GetMetatableByName(arrayMTName))
			return tbl.Value(), nil
		}))
		_ = jsonMod.SetString("is_array", st.NewFunc1("bcn.json.is_array", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			if len(args) == 0 {
				return moelua.Bool(false), nil
			}
			tbl := cur.TableOf(args[0])
			if tbl == nil {
				return moelua.Bool(false), nil
			}
			mt := tbl.Metatable()
			arrayMT := cur.GetMetatableByName(arrayMTName)
			return moelua.Bool(mt != nil && arrayMT != nil && cur.RawEqual(mt.Value(), arrayMT.Value())), nil
		}))
		_ = jsonMod.SetString("strip_nulls", st.NewFunc1("bcn.json.strip_nulls", func(_ *moelua.State, args []moelua.Value) (moelua.Value, error) {
			if len(args) == 0 {
				return moelua.Nil(), nil
			}
			return args[0], nil
		}))
		_ = jsonMod.SetString("decode", st.NewFunc1("bcn.json.decode", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			raw, _ := cur.ToString(args[0])
			var v any
			if err := json.Unmarshal([]byte(raw), &v); err != nil {
				return moelua.Nil(), err
			}
			return goToLua(cur, v), nil
		}))
		_ = jsonMod.SetString("encode", st.NewFunc1("bcn.json.encode", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			b, err := json.Marshal(luaToGo(cur, args[0]))
			if err != nil {
				return moelua.Nil(), err
			}
			return cur.String(string(b)), nil
		}))
		_ = mod.SetString("json", jsonMod.Value())

		yamlMod := st.NewTable(0, 1)
		_ = yamlMod.SetString("decode", st.NewFunc1("bcn.yaml.decode", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			raw, _ := cur.ToString(args[0])
			out := cur.NewTable(0, 2)
			for _, line := range strings.Split(raw, "\n") {
				k, v, ok := strings.Cut(strings.TrimSpace(line), ":")
				if ok {
					_ = out.SetString(strings.TrimSpace(k), cur.String(strings.TrimSpace(v)))
				}
			}
			return out.Value(), nil
		}))
		_ = mod.SetString("yaml", yamlMod.Value())

		textMod := st.NewTable(0, 1)
		_ = textMod.SetString("trim", st.NewFunc1("bcn.text.trim", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			raw, _ := cur.ToString(args[0])
			return cur.String(strings.TrimSpace(raw)), nil
		}))
		_ = mod.SetString("text", textMod.Value())

		pathMod := st.NewTable(0, 1)
		_ = pathMod.SetString("join", st.NewFunc1("bcn.path.join", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			parts := make([]string, 0, len(args))
			for _, a := range args {
				p, _ := cur.ToString(a)
				parts = append(parts, p)
			}
			return cur.String(path.Join(parts...)), nil
		}))
		_ = mod.SetString("path", pathMod.Value())

		_ = mod.SetString("timer_max_delay_ms", moelua.Int(21474836460))
		_ = mod.SetString("monotonic_ms", st.NewFunc1("bcn.monotonic_ms", func(_ *moelua.State, _ []moelua.Value) (moelua.Value, error) {
			return moelua.Int(nowMS), nil
		}))
		return []moelua.Value{mod.Value()}, nil
	}); err != nil {
		t.Fatalf("preload bcn: %v", err)
	}

	if err := s.Preload("bcn.fs", func(st *moelua.State, _ []moelua.Value) ([]moelua.Value, error) {
		mod := st.NewTable(0, 2)
		_ = mod.SetString("list", st.NewFunc1("bcn.fs.list", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			dir, _ := cur.ToString(args[0])
			entries, ok := fsDirs[dir]
			if !ok {
				return moelua.Nil(), &vm.LuaError{Val: cur.String("not found: " + dir)}
			}
			tbl := cur.NewTable(len(entries), 0)
			for i, name := range entries {
				_ = tbl.SetInt(int64(i+1), cur.String(name))
			}
			return tbl.Value(), nil
		}))
		_ = mod.SetString("read", st.NewFunc1("bcn.fs.read", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			p, _ := cur.ToString(args[0])
			content, ok := fsFiles[p]
			if !ok {
				return moelua.Nil(), &vm.LuaError{Val: cur.String("not found: " + p)}
			}
			return cur.String(content), nil
		}))
		return []moelua.Value{mod.Value()}, nil
	}); err != nil {
		t.Fatalf("preload bcn.fs: %v", err)
	}

	if err := s.Preload("bcn.process", func(st *moelua.State, _ []moelua.Value) ([]moelua.Value, error) {
		mod := st.NewTable(0, 1)
		_ = mod.SetString("_begin", st.NewFunc("bcn.process._begin", func(cur *moelua.State, args []moelua.Value) ([]moelua.Value, error) {
			opts := cur.TableOf(args[0])
			argsTbl := cur.TableOf(opts.GetString("args"))
			n := int(argsTbl.Len())
			cmdArgs := make([]string, 0, n)
			for i := 1; i <= n; i++ {
				a, _ := cur.ToString(argsTbl.GetInt(int64(i)))
				cmdArgs = append(cmdArgs, a)
			}
			tmo, _ := opts.GetString("timeout_ms").ToInt()
			calls = append(calls, cliCall{args: cmdArgs, timeoutMS: tmo})
			inFlight++
			if inFlight > maxInFlight {
				maxInFlight = inFlight
			}
			key := strings.Join(cmdArgs, " ")
			spec := handlers[key]
			return []moelua.Value{cur.String(key), moelua.Int(int64(spec.yields))}, nil
		}))
		_ = mod.SetString("_finish", st.NewFunc1("bcn.process._finish", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			key, _ := cur.ToString(args[0])
			inFlight--
			spec, ok := handlers[key]
			if !ok {
				t.Fatalf("unexpected agy invocation: %q", key)
			}
			if spec.errCode != "" {
				errTbl := cur.NewTable(0, 2)
				_ = errTbl.SetString("code", cur.String(spec.errCode))
				_ = errTbl.SetString("message", cur.String(spec.errMsg))
				return moelua.Nil(), &vm.LuaError{Val: errTbl.Value()}
			}
			out := cur.NewTable(0, 3)
			_ = out.SetString("code", moelua.Int(spec.code))
			_ = out.SetString("stdout", cur.String(spec.stdout))
			_ = out.SetString("stderr", cur.String(spec.stderr))
			return out.Value(), nil
		}))
		_ = mod.SetString("_tick", st.NewFunc1("bcn.process._tick", func(_ *moelua.State, _ []moelua.Value) (moelua.Value, error) {
			nowMS += 50
			return moelua.Nil(), nil
		}))
		return []moelua.Value{mod.Value()}, nil
	}); err != nil {
		t.Fatalf("preload bcn.process: %v", err)
	}

	// Cooperative coroutine scheduler implementing async bcn.fork / bcn.wait / bcn.wakeup
	// and yielding process.run inside real Lua 5.5 coroutines.
	s.SetGlobal("TEST_TIMEOUT_MS", moelua.Int(timeoutMS))
	vals, err := s.DoString(`
		local bcn = require "bcn"
		local proc = require "bcn.process"

		local ready = {}
		local waiting = {}

		function bcn.fork(fn, ...)
			local args = table.pack(...)
			local co = coroutine.create(function()
				fn(table.unpack(args, 1, args.n))
			end)
			ready[#ready + 1] = co
			return co
		end

		function bcn.wait(token)
			local co = coroutine.running()
			waiting[token] = co
			coroutine.yield("wait")
		end

		function bcn.wakeup(token)
			local co = waiting[token]
			if co ~= nil then
				waiting[token] = nil
				ready[#ready + 1] = co
			end
		end

		function proc.run(opts)
			local key, ticks = proc._begin(opts)
			for _ = 1, ticks do
				coroutine.yield("tick")
				proc._tick()
			end
			return proc._finish(key)
		end

		local inspection = require "inspection"
		local result
		local root = coroutine.create(function()
			result = inspection.inspect("/ws", TEST_TIMEOUT_MS)
		end)
		ready[#ready + 1] = root

		local steps = 0
		while #ready > 0 do
			steps = steps + 1
			assert(steps < 200, "scheduler deadlock")
			local co = table.remove(ready, 1)
			local ok, tag = coroutine.resume(co)
			assert(ok, tostring(tag))
			if coroutine.status(co) ~= "dead" and tag == "tick" then
				ready[#ready + 1] = co
			end
		end
		assert(coroutine.status(root) == "dead", "inspect coroutine did not finish")
		return bcn.json.encode(result)
	`)
	if err != nil {
		t.Fatalf("lua execution failed: %v", err)
	}
	encoded, ok := s.ToString(vals[0])
	if !ok {
		t.Fatalf("expected JSON string result, got %v", vals[0])
	}
	var res inspectResult
	if err := json.Unmarshal([]byte(encoded), &res); err != nil {
		t.Fatalf("unmarshal result %s: %v", encoded, err)
	}
	return res, calls, maxInFlight
}

func TestOfflineInspect(t *testing.T) {
	baseDirs := map[string][]string{
		"/ws/.agents/skills":                   {"ws-skill"},
		"~/.gemini/skills":                     {"personal-skill"},
		"~/.gemini/antigravity-cli/mcp":        {"docs"},
		"~/.gemini/antigravity-cli/mcp/docs":   {"search.json"},
	}
	baseFiles := map[string]string{
		"/ws/.agents/skills/ws-skill/SKILL.md":              "---\nname: ws-skill\ndescription: Workspace skill\n---\nbody\n",
		"~/.gemini/skills/personal-skill/SKILL.md":          "---\nname: personal-skill\ndescription: Personal skill\n---\nbody\n",
		"~/.gemini/antigravity-cli/mcp/docs/search.json":    `{"name":"search","description":"Search docs"}`,
	}
	mcpOutput := "NAME  TYPE  STATUS  TARGET\ndocs  stdio  enabled  docs-mcp\nlegacy  stdio  disabled  legacy-mcp\n"
	modelsOutput := "gemini-4-neon-xhigh  Gemini 4 Neon (XHigh)\ngemini-4-neon-medium  Gemini 4 Neon (Medium)\n"

	t.Run("version_failure_returns_unavailable", func(t *testing.T) {
		res, calls, _ := runInspectLua(t, 15000, baseDirs, baseFiles, map[string]cliSpec{
			"--version": {code: 1, stderr: "agy not found"},
		})
		if res.Available {
			t.Fatalf("expected available=false, got true: %+v", res)
		}
		if res.Version != nil {
			t.Fatalf("expected nil version, got %v", *res.Version)
		}
		if len(res.Models) != 0 || len(res.Skills) != 0 || len(res.MCPServers) != 0 {
			t.Fatalf("expected empty arrays on version failure, got %+v", res)
		}
		if res.Error == nil || *res.Error != "agy not found" {
			t.Fatalf("expected error='agy not found', got %v", res.Error)
		}
		if len(calls) != 1 {
			t.Fatalf("expected only --version call on failure, got %+v", calls)
		}
	})

	t.Run("models_timeout_preserves_skills_and_mcp", func(t *testing.T) {
		res, calls, maxInFlight := runInspectLua(t, 15000, baseDirs, baseFiles, map[string]cliSpec{
			"--version": {code: 0, stdout: "1.5.23", yields: 1},
			"models":    {errCode: "timeout", errMsg: "io: timed out after 14950ms", yields: 3},
			"mcp list":  {code: 0, stdout: mcpOutput, yields: 1},
		})
		if !res.Available {
			t.Fatalf("expected available=true when --version succeeded, got %+v", res)
		}
		if res.Version == nil || *res.Version != "1.5.23" {
			t.Fatalf("expected version='1.5.23', got %+v", res.Version)
		}
		if len(res.Models) != 0 {
			t.Fatalf("expected empty models on timeout, got %+v", res.Models)
		}
		if len(res.Skills) != 2 || res.Skills[0].Name != "ws-skill" || res.Skills[1].Name != "personal-skill" {
			t.Fatalf("expected local skills preserved, got %+v", res.Skills)
		}
		if len(res.MCPServers) != 2 || res.MCPServers[0].Name != "docs" || len(res.MCPServers[0].Tools) != 1 {
			t.Fatalf("expected mcp_servers preserved, got %+v", res.MCPServers)
		}
		if res.Error == nil || *res.Error != "agy models timed out" {
			t.Fatalf("expected error='agy models timed out', got %v", res.Error)
		}
		if maxInFlight < 2 {
			t.Fatalf("expected concurrent models and mcp list execution, maxInFlight=%d", maxInFlight)
		}
		if len(calls) != 3 {
			t.Fatalf("expected 3 CLI calls, got %+v", calls)
		}
		if calls[0].timeoutMS != 15000 || calls[1].timeoutMS != 14950 || calls[2].timeoutMS != 14950 {
			t.Fatalf("expected shared remaining() budgets [15000, 14950, 14950], got [%d, %d, %d]",
				calls[0].timeoutMS, calls[1].timeoutMS, calls[2].timeoutMS)
		}
	})

	t.Run("mcp_failure_preserves_skills_and_models", func(t *testing.T) {
		res, _, maxInFlight := runInspectLua(t, 15000, baseDirs, baseFiles, map[string]cliSpec{
			"--version": {code: 0, stdout: "1.5.23"},
			"models":    {code: 0, stdout: modelsOutput, yields: 2},
			"mcp list":  {code: 1, stderr: "mcp unavailable", yields: 1},
		})
		if !res.Available {
			t.Fatalf("expected available=true, got %+v", res)
		}
		if len(res.Models) != 1 || res.Models[0].ID != "gemini-4-neon" || len(res.Models[0].Efforts) != 2 {
			t.Fatalf("expected models preserved, got %+v", res.Models)
		}
		if len(res.Skills) != 2 {
			t.Fatalf("expected skills preserved, got %+v", res.Skills)
		}
		if len(res.MCPServers) != 0 {
			t.Fatalf("expected empty mcp_servers on mcp failure, got %+v", res.MCPServers)
		}
		if res.Error == nil || *res.Error != "mcp unavailable" {
			t.Fatalf("expected error='mcp unavailable', got %v", res.Error)
		}
		if maxInFlight < 2 {
			t.Fatalf("expected concurrent execution, maxInFlight=%d", maxInFlight)
		}
	})

	t.Run("all_succeed_concurrently", func(t *testing.T) {
		res, _, maxInFlight := runInspectLua(t, 15000, baseDirs, baseFiles, map[string]cliSpec{
			"--version": {code: 0, stdout: "1.5.23"},
			"models":    {code: 0, stdout: modelsOutput, yields: 2},
			"mcp list":  {code: 0, stdout: mcpOutput, yields: 1},
		})
		if !res.Available || res.Error != nil {
			t.Fatalf("expected clean success, got %+v", res)
		}
		if len(res.Models) != 1 || len(res.Skills) != 2 || len(res.MCPServers) != 2 {
			t.Fatalf("unexpected inspection result: %+v", res)
		}
		if maxInFlight < 2 {
			t.Fatalf("expected concurrent execution, maxInFlight=%d", maxInFlight)
		}
	})

	t.Run("both_models_and_mcp_fail_preserves_skills", func(t *testing.T) {
		res, _, maxInFlight := runInspectLua(t, 15000, baseDirs, baseFiles, map[string]cliSpec{
			"--version": {code: 0, stdout: "1.5.23"},
			"models":    {errCode: "timeout", errMsg: "io: timed out", yields: 2},
			"mcp list":  {code: 1, stderr: "mcp failed", yields: 1},
		})
		if !res.Available {
			t.Fatalf("expected available=true, got %+v", res)
		}
		if len(res.Skills) != 2 || len(res.Models) != 0 || len(res.MCPServers) != 0 {
			t.Fatalf("expected skills preserved and models/mcp empty, got %+v", res)
		}
		if res.Error == nil || *res.Error != "agy models timed out; mcp failed" {
			t.Fatalf("expected combined error, got %v", res.Error)
		}
		if maxInFlight < 2 {
			t.Fatalf("expected concurrent execution, maxInFlight=%d", maxInFlight)
		}
	})
}
