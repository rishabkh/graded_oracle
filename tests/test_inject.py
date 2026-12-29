import pytest

from oracle.inject import (Injection, InjectionError, inject_covers,
                           inject_invariants, strip_assertions)

SIMPLE = """module m (
    input wire clk,
    output reg q
);
    always @(posedge clk) q <= ~q;
endmodule
"""

TWO_MODULES = """module top (input wire clk);
    wire w;
    helper h (.clk(clk));
endmodule

module helper (input wire clk);
    reg r;
endmodule
"""

COMMENT_TRAP = """module m (input wire clk);
    // a fake endmodule in a comment
    /* endmodule also here */
    reg r;
endmodule
"""


def _line(text: str, n: int) -> str:
    return text.splitlines()[n - 1]


def test_basic_injection_and_line_map():
    inj = inject_covers(SIMPLE, "m", "clk", ["a == 1"], ["b == 2"])
    lines = inj.text.splitlines()
    assert any("ORACLE-INJECTED VACUITY CHECK" in l for l in lines)
    assert len(inj.line_map) == 2
    kinds = []
    for lineno, (kind, expr) in sorted(inj.line_map.items()):
        assert f"cover ({expr});" in _line(inj.text, lineno)
        kinds.append(kind)
    assert kinds == ["antecedent", "sanity"]
    # block sits inside the module, before endmodule
    assert inj.text.rstrip().endswith("endmodule")


def test_injects_into_named_module_not_last():
    inj = inject_covers(TWO_MODULES, "top", "clk", ["w"], [])
    end_of_top = inj.text.index("endmodule")
    cover_pos = inj.text.index("cover (w);")
    assert cover_pos < end_of_top  # inside `top`, not appended to `helper`


def test_endmodule_in_comment_is_ignored():
    inj = inject_covers(COMMENT_TRAP, "m", "clk", ["r"], [])
    # cover must land after the real code, before the real endmodule
    assert inj.text.index("cover (r);") > inj.text.index("reg r;")


def test_clock_name_is_used():
    inj = inject_covers(SIMPLE, "m", "i_clk", ["a"], [])
    assert "always @(posedge i_clk) begin" in inj.text


def test_missing_top_module_raises():
    with pytest.raises(InjectionError):
        inject_covers(SIMPLE, "nope", "clk", ["a"], [])


def test_missing_endmodule_raises():
    with pytest.raises(InjectionError):
        inject_covers("module m (input wire clk);\n  reg r;\n", "m", "clk", ["a"], [])


def test_invariant_injection_combinational_asserts():
    inj = inject_invariants(SIMPLE, "m", ["sa == sb", "cnt <= 4'd9"])
    assert "ORACLE-INJECTED INVARIANTS" in inj.text
    assert "always @(*) begin" in inj.text
    for lineno, (kind, expr) in sorted(inj.line_map.items()):
        assert kind == "invariant"
        assert f"assert ({expr});" in _line(inj.text, lineno)
    assert len(inj.line_map) == 2
    assert inj.text.rstrip().endswith("endmodule")


def test_invariant_injection_targets_named_module():
    inj = inject_invariants(TWO_MODULES, "top", ["w"])
    assert inj.text.index("assert (w);") < inj.text.index("endmodule")


def test_invariant_injection_missing_module_raises():
    with pytest.raises(InjectionError):
        inject_invariants(SIMPLE, "nope", ["a"])


def test_invariant_injection_empty_list_is_identity():
    inj = inject_invariants(SIMPLE, "m", [])
    assert inj.text == SIMPLE
    assert inj.line_map == {}


# 23 Dec 2026: each of these made the 1-step check say PROVEN with nothing
# proven; every checker that inserts facts goes through here
@pytest.mark.parametrize("bad, says", [
    ("$initstate || q", "$initstate"),
    ("(q = 1'b0) == 1'b0", "assign"),
    ("q); assume(!q", ";"),
])
def test_an_invariant_that_does_more_than_read_the_design_is_refused(bad, says):
    with pytest.raises(InjectionError) as got:
        inject_invariants(SIMPLE, "m", ["q == q", bad])
    assert bad in str(got.value) and says in str(got.value)


def test_the_graders_own_expressions_can_skip_the_fact_rule():
    # the reachability checks negate the property's own covers; those are
    # not facts a model wrote
    inj = inject_invariants(SIMPLE, "m", ["!($initstate)"], check=False)
    assert "assert (!($initstate));" in inj.text


STRIP_SRC = """module m (input wire clk, input wire rst);
    reg [3:0] count = 0;
    always @(posedge clk) count <= count + 1;

    always @(posedge clk) begin
        if (rst)
            assert (count == 4'd0);
    end
    always @(*)
        assert (count <= 4'd9 && (count != 4'd3 || rst));
    always @(posedge clk) begin
        cover (count == 4'd5);
        assume (!rst);
    end
    // assert (this one is a comment);
endmodule
"""


def test_strip_removes_all_asserts():
    out = strip_assertions(STRIP_SRC)
    assert "assert" not in out.replace("// assert (this one is a comment);", "")


def test_strip_keeps_cover_assume_and_design():
    out = strip_assertions(STRIP_SRC)
    assert "cover (count == 4'd5);" in out
    assert "assume (!rst);" in out
    assert "count <= count + 1;" in out


def test_strip_leaves_valid_statement_in_guarded_position():
    # `if (rst) assert(...);` must not become `if (rst) <nothing>` —
    # the statement is replaced by an empty statement `;`.
    out = strip_assertions(STRIP_SRC)
    assert "if (rst)\n            ;" in out


def test_strip_handles_nested_parens():
    out = strip_assertions(STRIP_SRC)
    assert "count != 4'd3" not in out


def test_strip_ignores_comments():
    out = strip_assertions(STRIP_SRC)
    assert "// assert (this one is a comment);" in out


def test_strip_is_identity_when_no_asserts():
    src = "module m (input wire clk);\n    reg r;\nendmodule\n"
    assert strip_assertions(src) == src


def test_a_fact_calling_a_function_that_writes_a_signal_is_refused():
    # 27 Dec 2026: the fact only reads, the function it calls does not
    src = SIMPLE.replace("endmodule", "function f; input x; begin sb = sa; f = 1; end\n"
                                      "endfunction\nendmodule")
    with pytest.raises(InjectionError) as got:
        inject_invariants(src, "m", ["f(q)"])
    assert "'sb'" in str(got.value)
    assert "assert (q);" in inject_invariants(src, "m", ["q"]).text


# --- comments are read from left to right, as a tool reads them (28 Dec) ---

def test_a_comment_mark_inside_a_comment_or_a_text_hides_nothing():
    from oracle.inject import _mask_comments
    v = ("// one /* two\nassert (a);\n// three */ four\n"
         "/* five // six */ keep();\n$display(\"http://x /* y\"); after();\n")
    got = _mask_comments(v)
    assert "assert (a);" in got and "keep();" in got and "after();" in got
    assert "one" not in got and "four" not in got and "six" not in got
    assert len(got) == len(v) and got.count("\n") == v.count("\n")
    assert "assert" not in strip_assertions(v)
