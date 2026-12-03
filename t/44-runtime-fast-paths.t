use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Config;
use Math::Fractal::Noisemaker::Runtime;
use Math::Fractal::Noisemaker::UintMath qw(u32 umul uadd usub ushl ushr uand uor uxor);

# The runtime's per-pixel fast paths must return what its general paths
# return for the same arguments.

my $rt = Math::Fractal::Noisemaker::Runtime->new;
my $IVEC = 'Math::Fractal::Noisemaker::Runtime::IVec';
my $nan = 9**9**9 - 9**9**9;
my $inf = 9**9**9;
srand(20261203);

my @edges = (0, 1, 2, 15, 16, 31, 32, 0xFFFF, 0x10000, 0x7FFFFFFF, 0x80000000, 0xFFFFFFFF,
    4294967296, 4294967301, -1, -2, -0x80000000, -0xFFFFFFFF, 9007199254740991, 1.5, -2.75,
    1e19, $nan, $inf, -$inf);
my @words = (@edges, map { int(rand(2**32)) } 1 .. 400);
push @words, map { int(rand(2**52)) - 2**51 } 1 .. 100;

# The uint operators: the helpers applied to the masked operands, as the
# runtime computed them before its 64-bit integer forms.
my %helper = ('+' => \&uadd, '-' => \&usub, '*' => \&umul, '&' => \&uand, '|' => \&uor,
    '^' => \&uxor, '<<' => \&ushl, '>>' => \&ushr);
sub masked { $Config{ivsize} >= 8 ? (int($_[0]) & 0xFFFFFFFF) : u32(int $_[0]) }
for my $op (sort keys %helper) {
    my $mismatch = 0;
    for my $i (0 .. $#words) {
        my ($a, $b) = ($words[$i], $words[($i * 7 + 3) % @words]);
        my $want = $helper{$op}->(masked($a), masked($b));
        my $got = $rt->binary($op, $a, $b, 1, 'uint');
        $mismatch++ unless $got == $want;
    }
    is($mismatch, 0, "uint $op matches the UintMath helper");
}

# u32: the general integer coercion, masked.
{
    no warnings 'numeric';
    my @inputs = (@words, map({ $_ + 0.5 } @words[0 .. 50]), map({ -$_ - 0.25 } @words[0 .. 50]),
        9007199254740992, -9007199254740992, 9007199254740993, 2**60, -2**60, '12', '-7.5', '1e3');
    my $u32_mismatch = grep {
        Math::Fractal::Noisemaker::UintMath::u32($_)
            != (Math::Fractal::Noisemaker::UintMath::_int_operand($_) & 0xFFFFFFFF)
    } @inputs;
    is($u32_mismatch, 0, 'u32 matches the general integer coercion');
}

# hash_uint_lcg: the helper composition it replaces on 64-bit builds.
sub lcg_reference {
    my ($x) = @_;
    my $state = uadd(umul(u32($x), 747796405), 2891336453);
    my $word  = umul(uxor(ushr($state, ushr($state, 28) + 4), $state), 277803737);
    return uxor(ushr($word, 22), $word);
}
my $lcg_mismatch = grep {
    Math::Fractal::Noisemaker::UintMath::hash_uint_lcg($_) != lcg_reference($_)
} @words;
is($lcg_mismatch, 0, 'hash_uint_lcg matches its helper composition');

# Float + - * keep _bc2's operand order, shapes and unblessed results.
my @floats = (0.1, -3.25, 1e30, -0.0, 7);
for my $op ('+', '-', '*') {
    my $f = { '+' => sub { $_[0] + $_[1] }, '-' => sub { $_[0] - $_[1] }, '*' => sub { $_[0] * $_[1] } }->{$op};
    is($rt->binary($op, 1.5, 0.25, 1, 'float'), $f->(1.5, 0.25), "scalar $op scalar");
    is_deeply($rt->binary($op, [@floats], [reverse @floats], 4, 'float'),
        [map { $f->($floats[$_], (reverse @floats)[$_]) } 0 .. $#floats], "vector $op vector");
    is_deeply($rt->binary($op, [@floats], 2.5, 4, 'float'), [map { $f->($_, 2.5) } @floats], "vector $op scalar");
    is_deeply($rt->binary($op, 2.5, [@floats], 4, 'float'), [map { $f->(2.5, $_) } @floats], "scalar $op vector");
    my $mixed = $rt->binary($op, bless([3, -4], $IVEC), [0.5, 0.25], 2, 'float');
    is(ref $mixed, 'ARRAY', "an int vector operand of float $op gives a float vector");
}

# construct(1, x) and construct(1, x, 'int'|'uint'), against the general
# path, which an extra undefined component selects.
for my $x (@edges, 0.1, 1e-40, '12', '-7.5') {
    no warnings qw(numeric uninitialized);
    my $label = defined $x ? $x : 'undef';
    is(unpack('H*', pack 'd', $rt->construct(1, $x)), unpack('H*', pack 'd', $rt->construct(1, $x, undef)),
        "float scalar construct of $label");
    is($rt->construct(1, $x, 'int'), $rt->construct(1, $x, undef, 'int'), "int scalar construct of $label");
    is($rt->construct(1, $x, 'uint'), $rt->construct(1, $x, undef, 'uint'), "uint scalar construct of $label");
}
is($rt->construct(1, 'int'), 0, 'a lone base tag still builds a zero int');

# One-component swizzles read what the general path reads.
my $fvec = [0.1, -2.5, 3e38, 7];
my $ivec = bless [5.7, -6.2, 4294967295, 0], $IVEC;
for my $sw (qw(x y z w r g b a s t p q)) {
    is($rt->swizzle($fvec, $sw), $rt->swizzle($fvec, "$sw$sw")->[0], "float .$sw");
    is($rt->swizzle($ivec, $sw), int($rt->swizzle($ivec, "$sw$sw")->[0]), "int .$sw");
}

done_testing;
