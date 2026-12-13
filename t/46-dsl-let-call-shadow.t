use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";

use JSON::PP ();

use Math::Fractal::Noisemaker::DSL qw(compile_dsl);

my $effects = do {
    my $path = "$FindBin::Bin/../lib/Math/Fractal/Noisemaker/bundle/metadata.json";
    open my $fh, '<:raw', $path or die "cannot read bundle metadata $path: $!";
    local $/;
    JSON::PP->new->utf8->decode(scalar <$fh>)->{effects};
};

sub err_str {
    my ($code) = @_;
    my $ok = eval { $code->(); 1 };
    return $ok ? '' : "$@";
}

# Upstream resolveCall leaves a call unchanged when the name's symbol holds a
# value: `let noise = 5` leaves the noise effect callable, and the binding is
# substituted only in value positions. A callable partial or alias of the same
# name keeps the merge and rename behaviour. A binding name that answers no
# effect keeps refusing the call. (Port of test/dsl-let-call-shadow.test.js;
# the NM_REFERENCE_ROOT authority legs stay in noisemaker-for-cpu's own suite.)

my $SHADOW_EFFECT = "search synth, filter\nlet noise = 5\nnoise(scaleX: noise).write(o0)\nrender(o0)";
my $SHADOW_FILTER = "search synth, filter\nlet invert = 2\nnoise(scaleX: invert).invert().write(o0)\nrender(o0)";
my $UNRESOLVED    = "search synth\nlet nope = 5\nnope(scaleX: 1).write(o0)\nrender(o0)";

{
    my $plan = compile_dsl($SHADOW_EFFECT, $effects);
    my ($noise, $written) = @{ $plan->{chains}[0]{steps} };
    is($noise->{kind}, 'effect', 'value let shadow: the effect step stays an effect');
    is($noise->{effect_id}, 'synth/noise', 'value let shadow: the noise effect resolves');
    is($noise->{params}{scaleX}, 5, 'value let shadow: the binding substitutes in a value position');
    is($written->{kind}, 'write', 'value let shadow: the chain keeps its write step');
}

{
    my $plan = compile_dsl($SHADOW_FILTER, $effects);
    my ($noise, $invert) = @{ $plan->{chains}[0]{steps} };
    is($noise->{effect_id}, 'synth/noise', 'value let filter shadow: noise resolves');
    is($noise->{params}{scaleX}, 2, 'value let filter shadow: the binding substitutes');
    is($invert->{kind}, 'effect', 'value let filter shadow: the filter step stays an effect');
    is($invert->{effect_id}, 'filter/invert', 'value let filter shadow: invert resolves in the chain');
}

{
    my $plan = compile_dsl(
        "search synth\nlet scale = 7\nnoise(scaleX: scale, scaleY: scale).write(o0)\nrender(o0)",
        $effects,
    );
    my $step = $plan->{chains}[0]{steps}[0];
    is($step->{params}{scaleX}, 7, 'value let: substitutes into scaleX');
    is($step->{params}{scaleY}, 7, 'value let: substitutes into scaleY');
}

{
    my $plan = compile_dsl(
        "search synth\nlet noise = 5\nlet partial = noise(scaleX: 3)\npartial(scaleY: 9).write(o0)\nrender(o0)",
        $effects,
    );
    my $step = $plan->{chains}[0]{steps}[0];
    is($step->{effect_id}, 'synth/noise', 'partial let of a shadowed name: the effect resolves');
    is($step->{params}{scaleX}, 3, 'partial let of a shadowed name: partial args survive');
    is($step->{params}{scaleY}, 9, 'partial let of a shadowed name: call args merge');
}

{
    my $plan = compile_dsl(
        "search synth\nlet alias = noise\nalias(scaleX: 4).write(o0)\nrender(o0)",
        $effects,
    );
    my $step = $plan->{chains}[0]{steps}[0];
    is($step->{effect_id}, 'synth/noise', 'alias let: the call takes the aliased name');
    is($step->{params}{scaleX}, 4, 'alias let: the call args survive the rename');
}

{
    my $err = err_str(sub { compile_dsl($UNRESOLVED, $effects) });
    ok($err ne '', 'a value let that names no effect still refuses the call');
    like($err, qr/Binding "nope" is not callable/, 'the refusal keeps its not-callable message');
}

done_testing();
