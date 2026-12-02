use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";

use JSON::PP ();

use Math::Fractal::Noisemaker::DSL qw(compile_dsl);

# Port of noisemaker-cpu test/dsl-let-cycles.test.js: partial and call lets
# refuse direct and indirect declaration-time cycles, while non-cyclic
# partial lets, shadowed rebindings, overridden kwargs, and array literals
# stay accepted. The NM_REFERENCE_ROOT authority leg stays in
# noisemaker-for-cpu's own suite (see t/40-dsl-nonfinite-params.t).

# GAP-055. Declaration-time substitution keeps an unbound identifier only
# when its binding is still unresolved, so a partial or call let whose
# arguments reference themselves (directly or through aliases and other
# lets) throws S001 "Automation cycle detected: <chain>" when the let is
# declared, matching the pinned reference compiler.

my $effects = do {
    my $path = "$FindBin::Bin/../lib/Math/Fractal/Noisemaker/bundle/metadata.json";
    open my $fh, '<:raw', $path or die "cannot read bundle metadata $path: $!";
    local $/;
    JSON::PP->new->utf8->decode(scalar <$fh>)->{effects};
};

sub wrap_program {
    my ($body) = @_;
    return "search synth, filter, mixer\n$body\nnoise().write(o0)\nrender(o0)\n";
}

sub compile_outcome {
    my ($source) = @_;
    my $ok = eval { compile_dsl($source, $effects); 1 };
    return { ok => $ok, error => $@ };
}

my @CYCLIC_CASES = (
    ["let a = pick(noise(scaleX: a), solid())", 'a -> a'],
    ["let a = pick(noise(scaleX: a).tint(), solid())", 'a -> a'],
    ["let a = pick(solid(), noise(scaleX: a))", 'a -> a'],
    ["let a = 3\nlet a = pick(noise(scaleX: a), solid())", 'a -> a'],
    ["let a = #ff0000\nlet a = pick(noise(scaleX: a), solid())", 'a -> a'],
    ["let a = noise(scaleX: a)", 'a -> a'],
    ["let a = 3\nlet a = noise(scaleX: a)", 'a -> a'],
    ["let a = noise(scaleX: 2)\nlet a = a(scaleY: a)", 'a -> a'],
    ["let a = pick(noise().tint(color: vec3(a, 1, 1)), solid())", 'a -> a'],
    ["let a = pick(noise(scaleX: osc(min: a)), solid())", 'a -> a'],
    ["let a = pick(noise(scaleX: midi(1, min: a)), solid())", 'a -> a'],
    ["let a = pick(noise(scaleX: audio(a, band: 0)), solid())", 'a -> a'],
    ["let a = pick(noise(scaleX: pick(a, 2)), solid())", 'a -> a'],
    ["let x = noise\nlet a = pick(x(scaleX: a), solid())", 'a -> a'],
    ["let b = noise(scaleX: a)\nlet a = pick(b, solid())", 'a -> b -> a'],
    ["let b = noise(scaleX: a)\nlet a = pick(solid().blendMode(tex: b), solid())", 'a -> b -> a'],
    ["let b = osc(min: a)\nlet a = pick(noise(scaleX: b), solid())", 'a -> b -> a'],
    ["let b = vec3(a, 1, 1)\nlet a = pick(noise().tint(color: b), solid())", 'a -> b -> a'],
    ["let b = noise(scaleX: a)\nlet c = b(scaleY: 2)\nlet a = pick(c, solid())", 'a -> c -> a'],
    ["let b = noise(scaleX: a)\nlet c = b\nlet a = pick(c, solid())", 'a -> c -> a'],
    ["let b = noise(scaleX: a)\nlet c = noise(scaleX: b)\nlet a = pick(c, solid())", 'a -> c -> a'],
    ["let a = pick(noise(scaleX: b), solid())\nlet b = noise(scaleX: c)\nlet c = noise(scaleX: a)", 'c -> a -> b -> c'],
    ["noise().write(o0)\nlet a = pick(noise(scaleX: a), solid())", 'a -> a'],
);

for my $case (@CYCLIC_CASES) {
    my ($body, $cycle) = @$case;
    my $outcome = compile_outcome(wrap_program($body));
    ok(!$outcome->{ok}, "cycle rejected: $body") or next;
    my $err = $outcome->{error};
    isa_ok($err, 'Math::Fractal::Noisemaker::DSL::Error', "cycle error object: $body");
    is($err->code, 'S001', "cycle error code: $body");
    like("$err", qr/Automation cycle detected: \Q$cycle\E/, "cycle chain: $body");
}

my @ACCEPTED_CASES = (
    "let a = pick(noise(scaleX: 3), solid())",
    "let a = pick(noise(scaleX: 3).tint(), solid())",
    "let a = pick(noise(scaleX: a, scaleX: 3), solid())",
    "let a = pick(noise().tint(color: [a, 1, 1]), solid())",
    "let b = blendMode(tex: noise(scaleX: a))\nlet a = pick(solid().b(), solid())",
    "let a = noise(scaleX: 2)\nlet a = a(scaleY: 4)",
    "let a = 1\nlet b = noise(scaleX: a)\nlet a = pick(b, solid())",
    "let a = #ff0000\nlet b = noise(scaleX: a)\nlet c = b(scaleY: 2)\nlet a = pick(c, solid())",
    "let b = noise(scaleX: a)\nlet c = b(scaleX: 3)\nlet a = pick(c, solid())",
    "let b = noise(scaleX: a)\nlet a = 1\nlet c = b\nlet a = pick(c, solid())",
    "let a = pick(noise().subchain() { .tint(amount: a) }, solid())",
);

for my $body (@ACCEPTED_CASES) {
    my $source = wrap_program($body);
    my $outcome = compile_outcome($source);
    ok($outcome->{ok}, "accepted: $body") or diag("$outcome->{error}\nsource:\n$source");
}

done_testing();
