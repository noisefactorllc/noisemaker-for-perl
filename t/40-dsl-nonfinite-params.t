use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use POSIX ();
use Scalar::Util qw(blessed);

use JSON::PP ();
use Math::Fractal::Noisemaker::DSL qw(compile_dsl is_json_null);
use Math::Fractal::Noisemaker::Renderer qw(render_dsl render_effect);

# Port of noisemaker-cpu test/dsl-nonfinite-params.test.js: the DSL compiler
# passes non-finite and JSON-cloned let-bound numeric arguments through
# bool/member/palette parameter validation, matching the pinned reference
# compiler. Bool parameters coerce any Number argument with `value !== 0`
# (non-finite numbers yield true, and the JSON-cloned null coerces true the
# same way); member and palette parameters pass direct Infinity/-Infinity/NaN
# through and resolve let-bound ones (and -0) through the JSON clone (null /
# 0). The direct params-hash API keeps its existing strict validation.

# GAP-097. The pinned reference compiler (noisemaker, as recorded in the issue
# 74 evidence: REF ridges=true / channel=Infinity / channel=null / index=Infinity
# lines) evaluates a bool parameter from a Number argument with `value !== 0`,
# passes a direct non-finite Number through member/palette validation, and
# resolves a `let`-bound non-finite Number to its JSON-serialized form (null,
# with -0 becoming 0). The port matched float/int handling this way and must
# not throw DslError on these arguments either.

my $effects = do {
    my $path = "$FindBin::Bin/../lib/Math/Fractal/Noisemaker/bundle/metadata.json";
    open my $fh, '<:raw', $path or die "cannot read bundle metadata $path: $!";
    local $/;
    JSON::PP->new->utf8->decode(scalar <$fh>)->{effects};
};

my $INF = 9**9**9;
my $NAN = $INF - $INF;

my @NON_FINITE = ('1 / 0', '-1 / 0', '0 / 0');
my %NUMBER_VALUES = ('1 / 0' => $INF, '-1 / 0' => -$INF, '0 / 0' => $NAN);

my @CASES = (
    { label => 'noise(ridges: V)',       port_id => 'synth/noise',       param => 'ridges',   type => 'bool',
      template => "search synth\nnoise(ridges: V).write(o0)\nrender(o0)" },
    { label => 'curl(ridges: V)',        port_id => 'synth/curl',        param => 'ridges',   type => 'bool',
      template => "search synth, filter\ncurl(ridges: V).write(o0)\nrender(o0)" },
    { label => 'channel(channel: V)',    port_id => 'filter/channel',    param => 'channel',  type => 'member',
      template => "search synth, filter\nnoise().channel(channel: V).write(o0)\nrender(o0)" },
    { label => 'osc2d(oscType: V)',      port_id => 'synth/osc2d',       param => 'oscType',  type => 'member',
      template => "search synth\nosc2d(oscType: V).write(o0)\nrender(o0)" },
    { label => 'palette(index: V)',      port_id => 'filter/palette',    param => 'index',    type => 'palette',
      template => "search synth, filter\nnoise().palette(index: V).write(o0)\nrender(o0)" },
    { label => 'palette3d(index: V)',    port_id => 'filter3d/palette3d', param => 'index',   type => 'member',
      template => "search synth3d, filter3d, render\nnoise3d(seed: 1).palette3d(index: V).render3d().write(o0)\nrender(o0)" },
);

sub case_source {
    my ($case, $bound, $value) = @_;
    my @lines = split /\n/, $case->{template};
    my $program = join "\n", @lines[1 .. $#lines];
    $program =~ s/V/$bound ? 'x' : $value/e;
    return $bound ? "$lines[0]\nlet x = $value\n$program" : "$lines[0]\n$program";
}

sub port_param {
    my ($source, $port_id, $param) = @_;
    my $plan = compile_dsl($source, $effects);
    for my $chain (@{ $plan->{chains} }) {
        for my $step (@{ $chain->{steps} }) {
            next unless $step->{kind} eq 'effect' && $step->{effect_id} eq $port_id;
            return $step->{params}{$param} if exists $step->{params}{$param};
        }
    }
    return undef;
}

sub same_value {
    my ($left, $right) = @_;
    return 1 if is_json_null($left) && is_json_null($right);
    return 0 if defined $left != defined $right;
    return 0 if is_json_null($left) || is_json_null($right);
    # JS Object.is: NaN equals NaN, and 0 differs from -0. The compiler keeps
    # plain 0 (the JSON clone of -0) distinguishable from nothing here.
    return 1 if $left != $left && $right != $right;
    return $left == $right && (POSIX::signbit($left) ? 1 : 0) == (POSIX::signbit($right) ? 1 : 0);
}

# --- bool parameters coerce non-finite Number arguments with value !== 0 ------

{
    for my $case (grep { $_->{type} eq 'bool' } @CASES) {
        my $direct = port_param(case_source($case, 0, '1 / 0'), $case->{port_id}, $case->{param});
        ok(same_value(_coerced_bool($case, $direct), 1),
            "$case->{label}: 1 / 0 coerces true");
        my $bound = port_param(case_source($case, 1, '0 / 0'), $case->{port_id}, $case->{param});
        ok(same_value(_coerced_bool($case, $bound), 1),
            "$case->{label}: let x = 0 / 0 (null) coerces true");
    }
    is(_coerced_bool($CASES[0], port_param('search synth
noise(ridges: 0).write(o0)
render(o0)', 'synth/noise', 'ridges')), 0, 'noise(ridges: 0) coerces false');
    is(_coerced_bool($CASES[0], port_param('search synth
noise(ridges: 2).write(o0)
render(o0)', 'synth/noise', 'ridges')), 1, 'noise(ridges: 2) coerces true');
}

sub _coerced_bool {
    my ($case, $value) = @_;
    return 1 if is_json_null($value);
    return undef unless defined $value && !ref $value;
    return $value != 0 ? 1 : 0;
}

# --- member and palette parameters pass non-finite Numbers through and --------
# --- JSON-clone let-bound ones ------------------------------------------------

{
    for my $value (@NON_FINITE) {
        for my $case (grep { $_->{type} ne 'bool' } @CASES) {
            my $direct = port_param(case_source($case, 0, $value), $case->{port_id}, $case->{param});
            ok(same_value($direct, $NUMBER_VALUES{$value}),
                "$case->{label}: direct $value stays " . _describe($NUMBER_VALUES{$value}));
            my $bound = port_param(case_source($case, 1, $value), $case->{port_id}, $case->{param});
            ok(is_json_null($bound), "$case->{label}: let x = $value resolves to the JSON null")
                or diag('bound source: ' . case_source($case, 1, $value) . "\nbound value: "
                    . (defined $bound ? (ref($bound) || $bound) : 'undef'));
        }
    }
    my $bound_zero_channel = port_param(
        case_source($CASES[2], 1, '-0'), 'filter/channel', 'channel');
    ok(same_value($bound_zero_channel, 0), 'channel: let x = -0 resolves to 0');
    my $bound_zero_palette = port_param(
        case_source($CASES[4], 1, '-0'), 'filter/palette', 'index');
    ok(same_value($bound_zero_palette, 0), 'palette: let x = -0 resolves to 0');
}

sub _describe {
    my ($value) = @_;
    return 'null' if is_json_null($value) || !defined $value;
    return 'NaN' if $value != $value;
    return $value == 0 && POSIX::signbit($value) ? '-0' : 0 + $value;
}

# --- compiling non-finite boolean and member arguments emits no diagnostics ---

{
    my @warnings;
    {
        local $SIG{__WARN__} = sub { push @warnings, $_[0] };
        for my $case (@CASES) {
            for my $value (@NON_FINITE) {
                for my $bound (0, 1) {
                    compile_dsl(case_source($case, $bound, $value), $effects);
                }
            }
        }
    }
    is(scalar @warnings, 0, 'compiling non-finite arguments emits no diagnostics')
        or diag("warnings: @warnings");
}

# --- the direct params-hash API still rejects non-finite and numeric bools ----

{
    my $ok = eval { render_effect('filter/channel', { channel => $INF }, {}, width => 8, height => 8, seed => 1, time => 0); 1 };
    ok(!$ok, 'direct API rejects a non-finite member value');
    like($@ || '', qr/expected an integer or a named choice/, 'direct API member rejection message');
    $ok = eval { render_effect('synth/noise', { seed => 1, ridges => 2 }, {}, width => 8, height => 8, seed => 1, time => 0); 1 };
    ok(!$ok, 'direct API rejects a numeric boolean value');
    like($@ || '', qr/expected a boolean/, 'direct API boolean rejection message');
}

# --- runtime rendering handles non-finite and null member and palette values --
# --- without throwing ---------------------------------------------------------

{
    my @programs;
    for my $case (@CASES) {
        for my $value (@NON_FINITE) {
            for my $bound (0, 1) {
                push @programs, [ $case, $bound, $value, case_source($case, $bound, $value) ];
            }
        }
    }
    for my $entry (@programs) {
        my ($case, $bound, $value, $source) = @$entry;
        next if $case->{port_id} eq 'filter3d/palette3d';    # covered below
        my $surface = eval {
            render_dsl($source, width => 8, height => 8, time => 0.25, seed => 1);
        };
        ok($surface, "$case->{label} (bound=$bound, $value) renders") or diag($@ || 'no surface');
        next unless $surface;
        my $bad = grep { !defined $_ || $_ != $_ || abs($_) == $INF } @{ $surface->data };
        is($bad, 0, "$case->{label} (bound=$bound, $value) output is finite");
    }
}

# The palette3d runtime renders for these programs live in
# t/41-dsl-nonfinite-palette3d.t: the noise3d-driven volume chain is this
# port's multi-minute heavy tail, so that file feeds the identical palette3d
# + render3d runtime path from a one-iteration generator to stay bounded.

done_testing();
