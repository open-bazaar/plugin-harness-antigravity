package tests

import (
	"encoding/json"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/yuchanns/moelua"
	"github.com/yuchanns/moelua/vm"
)

type quotaWindow struct {
	Name            *string `json:"name"`
	DurationMinutes *int64  `json:"duration_minutes"`
	RemainingPct    float64 `json:"remaining_pct"`
	ResetsAtMS      *int64  `json:"resets_at_ms"`
}

type quotaSnapshot struct {
	ObservedAtMS int64         `json:"observed_at_ms"`
	Windows      []quotaWindow `json:"windows"`
}

type quotaCLICall struct {
	command   string
	args      []string
	dir       string
	timeoutMS int64
}

func newQuotaLuaState(t *testing.T, nowMS int64, runSpec cliSpec, calls *[]quotaCLICall) *moelua.State {
	t.Helper()

	s := moelua.New(
		moelua.WithLibs(moelua.LibSafe|moelua.LibPackageSafe),
		moelua.WithFS(os.DirFS("..")),
	)
	t.Cleanup(s.Close)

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
		mod := st.NewTable(0, 14)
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

		textMod := st.NewTable(0, 2)
		_ = textMod.SetString("trim", st.NewFunc1("bcn.text.trim", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			raw, _ := cur.ToString(args[0])
			return cur.String(strings.TrimSpace(raw)), nil
		}))
		_ = textMod.SetString("is_blank", st.NewFunc1("bcn.text.is_blank", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			raw, _ := cur.ToString(args[0])
			return moelua.Bool(strings.TrimSpace(raw) == ""), nil
		}))
		_ = mod.SetString("text", textMod.Value())

		timeMod := st.NewTable(0, 1)
		_ = timeMod.SetString("parse", st.NewFunc1("bcn.time.parse", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			raw, _ := cur.ToString(args[0])
			parsed, err := time.Parse(time.RFC3339, raw)
			if err != nil {
				return moelua.Nil(), err
			}
			return moelua.Int(parsed.UnixMilli()), nil
		}))
		_ = mod.SetString("time", timeMod.Value())

		_ = mod.SetString("now", st.NewFunc1("bcn.now", func(_ *moelua.State, _ []moelua.Value) (moelua.Value, error) {
			return moelua.Int(nowMS), nil
		}))
		_ = mod.SetString("monotonic_ms", st.NewFunc1("bcn.monotonic_ms", func(_ *moelua.State, _ []moelua.Value) (moelua.Value, error) {
			return moelua.Int(nowMS), nil
		}))
		_ = mod.SetString("timer_max_delay_ms", moelua.Int(21474836460))
		_ = mod.SetString("quit", st.NewFunc1("bcn.quit", func(_ *moelua.State, _ []moelua.Value) (moelua.Value, error) {
			return moelua.Nil(), nil
		}))
		_ = mod.SetString("start", st.NewFunc1("bcn.start", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			cur.SetGlobal("_CAPTURED_HANDLERS", args[0])
			return moelua.Nil(), nil
		}))
		return []moelua.Value{mod.Value()}, nil
	}); err != nil {
		t.Fatalf("preload bcn: %v", err)
	}

	if err := s.Preload("bcn.fs", func(st *moelua.State, _ []moelua.Value) ([]moelua.Value, error) {
		return []moelua.Value{st.NewTable(0, 0).Value()}, nil
	}); err != nil {
		t.Fatalf("preload bcn.fs: %v", err)
	}

	if err := s.Preload("bcn.process", func(st *moelua.State, _ []moelua.Value) ([]moelua.Value, error) {
		mod := st.NewTable(0, 1)
		_ = mod.SetString("run", st.NewFunc1("bcn.process.run", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			opts := cur.TableOf(args[0])
			cmd, _ := cur.ToString(opts.GetString("command"))
			dir, _ := cur.ToString(opts.GetString("dir"))
			tmo, _ := opts.GetString("timeout_ms").ToInt()
			argsTbl := cur.TableOf(opts.GetString("args"))
			n := int(argsTbl.Len())
			cmdArgs := make([]string, 0, n)
			for i := 1; i <= n; i++ {
				a, _ := cur.ToString(argsTbl.GetInt(int64(i)))
				cmdArgs = append(cmdArgs, a)
			}
			*calls = append(*calls, quotaCLICall{
				command:   cmd,
				args:      cmdArgs,
				dir:       dir,
				timeoutMS: tmo,
			})
			if runSpec.errCode != "" {
				errTbl := cur.NewTable(0, 2)
				_ = errTbl.SetString("code", cur.String(runSpec.errCode))
				_ = errTbl.SetString("message", cur.String(runSpec.errMsg))
				return moelua.Nil(), &vm.LuaError{Val: errTbl.Value()}
			}
			out := cur.NewTable(0, 3)
			_ = out.SetString("code", moelua.Int(runSpec.code))
			_ = out.SetString("stdout", cur.String(runSpec.stdout))
			_ = out.SetString("stderr", cur.String(runSpec.stderr))
			return out.Value(), nil
		}))
		return []moelua.Value{mod.Value()}, nil
	}); err != nil {
		t.Fatalf("preload bcn.process: %v", err)
	}

	return s
}

func TestOfflineQuota(t *testing.T) {
	observedAt, err := time.Parse(time.RFC3339, "2026-12-10T13:00:00Z")
	if err != nil {
		t.Fatal(err)
	}
	observedMS := observedAt.UnixMilli()

	// Real `agy usage --json` shape with active weekly bucket, disabled 5h bucket,
	// untouched 100% bucket whose reset matches window duration, and out-of-order buckets.
	sampleReport := `{
		"status": "SUCCESS",
		"command": {
			"name": "usage",
			"data": {
				"groups": [
					{
						"name": "Gemini Models",
						"buckets": [
							{
								"id": "gemini-weekly",
								"name": "Weekly Limit Remaining",
								"description": "You have hit your weekly limit.",
								"window": "weekly",
								"remaining_fraction": 0,
								"reset_time": "2026-12-13T00:47:46Z"
							},
							{
								"id": "gemini-5h",
								"name": "Five Hour Limit Remaining",
								"window": "5h",
								"disabled": true,
								"remaining_fraction": 1
							}
						]
					},
					{
						"name": "Claude and GPT models",
						"buckets": [
							{
								"id": "3p-weekly",
								"name": "Weekly Limit Remaining",
								"window": "weekly",
								"remaining_fraction": 1,
								"reset_time": "2026-12-17T13:00:00Z"
							},
							{
								"id": "3p-5h",
								"name": "Five Hour Limit Remaining",
								"window": "5h",
								"remaining_fraction": 0.75,
								"reset_time": "2026-12-10T16:30:00Z"
							}
						]
					}
				]
			}
		}
	}`

	t.Run("usage_subcommand_parses_report", func(t *testing.T) {
		var calls []quotaCLICall
		s := newQuotaLuaState(t, observedMS, cliSpec{code: 0, stdout: sampleReport}, &calls)
		vals, err := s.DoString(`
			local bcn = require "bcn"
			local quota = require "quota"
			local res = quota.read_account_quota("/ws", 15000)
			return bcn.json.encode(res)
		`)
		if err != nil {
			t.Fatalf("lua execution failed: %v", err)
		}
		if len(calls) != 1 {
			t.Fatalf("expected 1 CLI call, got %d", len(calls))
		}
		got := calls[0]
		if got.command != "agy" || len(got.args) != 2 || got.args[0] != "usage" || got.args[1] != "--json" {
			t.Fatalf("expected `agy usage --json`, got command=%q args=%v", got.command, got.args)
		}
		if got.dir != "/ws" || got.timeoutMS != 15000 {
			t.Fatalf("expected dir=/ws timeout=15000, got dir=%q timeout=%d", got.dir, got.timeoutMS)
		}

		encoded, ok := s.ToString(vals[0])
		if !ok {
			t.Fatalf("expected JSON string, got %v", vals[0])
		}
		var snap quotaSnapshot
		if err := json.Unmarshal([]byte(encoded), &snap); err != nil {
			t.Fatalf("unmarshal %s: %v", encoded, err)
		}
		if snap.ObservedAtMS != observedMS {
			t.Fatalf("observed_at_ms = %d, want %d", snap.ObservedAtMS, observedMS)
		}
		if len(snap.Windows) != 3 {
			t.Fatalf("expected 3 enabled windows, got %+v", snap.Windows)
		}
		if snap.Windows[0].Name == nil || *snap.Windows[0].Name != "Gemini Models" || snap.Windows[0].RemainingPct != 0 || snap.Windows[0].ResetsAtMS == nil {
			t.Fatalf("unexpected window[0]: %+v", snap.Windows[0])
		}
		// Within the second group, 5h (300m) must sort before weekly (10080m), and untouched 100% weekly resets_at_ms must be nil.
		if snap.Windows[1].DurationMinutes == nil || *snap.Windows[1].DurationMinutes != 300 || snap.Windows[1].RemainingPct != 75 || snap.Windows[1].ResetsAtMS == nil {
			t.Fatalf("unexpected window[1]: %+v", snap.Windows[1])
		}
		if snap.Windows[2].DurationMinutes == nil || *snap.Windows[2].DurationMinutes != 10080 || snap.Windows[2].RemainingPct != 100 || snap.Windows[2].ResetsAtMS != nil {
			t.Fatalf("unexpected window[2]: %+v", snap.Windows[2])
		}
	})

	t.Run("nonzero_exit_returns_nil", func(t *testing.T) {
		var calls []quotaCLICall
		s := newQuotaLuaState(t, observedMS, cliSpec{code: 1, stderr: "Please sign in to view account usage"}, &calls)
		vals, err := s.DoString(`
			local quota = require "quota"
			return quota.read_account_quota("/ws", 15000) == nil
		`)
		if err != nil {
			t.Fatalf("lua execution failed: %v", err)
		}
		if !vals[0].IsTrue() {
			t.Fatalf("expected nil on non-zero exit")
		}
		if len(calls) != 1 || len(calls[0].args) != 2 || calls[0].args[0] != "usage" || calls[0].args[1] != "--json" {
			t.Fatalf("expected `agy usage --json`, got %+v", calls)
		}
	})

	t.Run("timeout_returns_nil", func(t *testing.T) {
		var calls []quotaCLICall
		s := newQuotaLuaState(t, observedMS, cliSpec{errCode: "timeout", errMsg: "io: timed out"}, &calls)
		vals, err := s.DoString(`
			local quota = require "quota"
			return quota.read_account_quota("/ws", 15000) == nil
		`)
		if err != nil {
			t.Fatalf("lua execution failed: %v", err)
		}
		if !vals[0].IsTrue() {
			t.Fatalf("expected nil on timeout")
		}
	})
}

func TestOfflineStartCapabilities(t *testing.T) {
	var calls []quotaCLICall
	s := newQuotaLuaState(t, 1000, cliSpec{
		code:   0,
		stdout: `{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini","buckets":[{"id":"g-5h","window":"5h","remaining_fraction":0.5}]}]}}}`,
	}, &calls)

	vals, err := s.DoString(`
		local bcn = require "bcn"
		require "main"
		local h = _CAPTURED_HANDLERS

		local cap_default = h.start({ agent_id = "a1", workspace = "/ws" }, {})
		local q_default = h.read_quota(10000)

		local cap_empty = h.start({ agent_id = "a1", workspace = "/ws" }, { api_key = "" })

		local cap_key = h.start({ agent_id = "a1", workspace = "/ws" }, { api_key = "secret-key" })
		local q_key = h.read_quota(10000)

		return bcn.json.encode({
			cap_default = cap_default,
			has_q_default = q_default ~= nil,
			cap_empty = cap_empty,
			cap_key = cap_key,
			has_q_key = q_key ~= nil,
		})
	`)
	if err != nil {
		t.Fatalf("lua execution failed: %v", err)
	}
	encoded, ok := s.ToString(vals[0])
	if !ok {
		t.Fatalf("expected JSON string, got %v", vals[0])
	}
	var out struct {
		CapDefault  map[string]any `json:"cap_default"`
		HasQDefault bool           `json:"has_q_default"`
		CapEmpty    map[string]any `json:"cap_empty"`
		CapKey      map[string]any `json:"cap_key"`
		HasQKey     bool           `json:"has_q_key"`
	}
	if err := json.Unmarshal([]byte(encoded), &out); err != nil {
		t.Fatalf("unmarshal %s: %v", encoded, err)
	}
	if out.CapDefault["quota"] != true || out.CapDefault["quota_key"] != "default" {
		t.Fatalf("cap_default = %+v, want quota=true quota_key=default", out.CapDefault)
	}
	if !out.HasQDefault {
		t.Fatalf("expected read_quota to return snapshot when api_key is unset")
	}
	if out.CapEmpty["quota"] != true || out.CapEmpty["quota_key"] != "default" {
		t.Fatalf("cap_empty = %+v, want quota=true quota_key=default", out.CapEmpty)
	}
	if out.CapKey["quota"] != false {
		t.Fatalf("cap_key = %+v, want quota=false", out.CapKey)
	}
	if _, hasKey := out.CapKey["quota_key"]; hasKey {
		t.Fatalf("cap_key should not set quota_key when quota=false: %+v", out.CapKey)
	}
	if out.HasQKey {
		t.Fatalf("expected read_quota to return nil when api_key is set")
	}
	if len(calls) != 1 || len(calls[0].args) != 2 || calls[0].args[0] != "usage" || calls[0].args[1] != "--json" {
		t.Fatalf("expected exactly 1 `agy usage --json` call (none for api_key), got %+v", calls)
	}
}
