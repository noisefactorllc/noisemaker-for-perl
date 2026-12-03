use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Spec;
use Math::Fractal::Noisemaker::Runtime;
use Math::Fractal::Noisemaker::UintMath ();
use Math::Fractal::Noisemaker::Transpiler::Build ();

# The bundle lowers the Noise3D lattice hash to scalar uint32 words, as the
# pinned CPU oracle does. The scalar hash must apply the same uint32
# primitives to the same words in the same order, and return the same bits,
# as the vector hash that the transpiler emits.

my $VECTOR = $Math::Fractal::Noisemaker::Transpiler::Build::NOISE4D_VECTOR_HASH;
my $SCALAR = $Math::Fractal::Noisemaker::Transpiler::Build::NOISE4D_SCALAR_HASH;

# The scalar hash has a 64-bit integer form and a UintMath helper form. A
# 32-bit-IV perl compiles the helper form; check it on this build too.
(my $SCALAR_HELPERS = $SCALAR) =~ s/\QMath::Fractal::Noisemaker::UintMath::IV64()\E/0/g;
is(scalar(() = $SCALAR =~ /\QMath::Fractal::Noisemaker::UintMath::IV64()\E/g), 1,
    'the scalar hash selects its integer form once');

sub f32_bits { unpack 'f', pack 'L', $_[0] }

sub compile_hash {
    my ($text, $seed) = @_;
    my $hash = eval "my \$rt = Math::Fractal::Noisemaker::Runtime->new;\n"
        . "my \$_u_seed = \$seed;\nmy \$hash4__vec4_vec4;\n$text\n\$hash4__vec4_vec4;";
    die $@ if $@;
    return $hash;
}

# Run one hash and record every uint32 multiply it makes. The vector hash
# multiplies through the runtime's uint operator; the helper form calls umul
# directly. A umul call inside the runtime operator is not recorded twice.
sub run_hash {
    my ($hash, $p, $k) = @_;
    my @calls;
    my $inside_operator = 0;
    my $umul = \&Math::Fractal::Noisemaker::UintMath::umul;
    my $int_scalar = \&Math::Fractal::Noisemaker::Runtime::_int_scalar;
    my $record = sub { push @calls, "$_[0]*$_[1]" unless $inside_operator; $umul->(@_) };
    my $record_operator = sub {
        my ($op, $a, $b, $base) = @_;
        return $int_scalar->(@_) unless $op eq '*' && $base eq 'uint';
        push @calls, ($a & 0xFFFFFFFF) . '*' . ($b & 0xFFFFFFFF);
        $inside_operator = 1;
        my $r = $int_scalar->(@_);
        $inside_operator = 0;
        return $r;
    };
    no warnings 'redefine';
    local *Math::Fractal::Noisemaker::UintMath::umul = $record;
    local *Math::Fractal::Noisemaker::Runtime::umul = $record;
    local *Math::Fractal::Noisemaker::Runtime::_int_scalar = $record_operator;
    my $value = $hash->([@$p], [@$k]);
    return { bits => unpack('H*', pack 'd>', $value), umul => \@calls };
}

my $nan = 9**9**9 - 9**9**9;
my $inf = 9**9**9;
my $negative_zero = f32_bits(0x80000000);
my @points = (
    [-1, -129, -17, 0],
    [map { f32_bits($_) } 0x3a83126e, 0x3a83126f, 0x3a831270, 0xba83126f],
    [2147483.5, 2147483.75, -2147483.5, -2147483.75],
    [4294967.5, -4294967.5, 0, $negative_zero],
    [$nan, $inf, -$inf, $negative_zero],
    [1, 7, -23, 3],
);
my @offsets = ([1, 127.1, 269.5, 419.2], [0, 1, 1, 0], [0, 0, 0, 0], [128.1, 270.5, 420.2, 419.2]);

for my $seed (0, 1, 3, 42, 2554438879, 3288234145, 4294967295) {
    my $vector  = compile_hash($VECTOR, $seed);
    my $scalar  = compile_hash($SCALAR, $seed);
    my $helpers = compile_hash($SCALAR_HELPERS, $seed);
    for my $p (@points) {
        for my $k (@offsets) {
            my $want = run_hash($vector, $p, $k);
            is(scalar @{ $want->{umul} }, 12, "vector hash multiplies twelve words (seed $seed)")
                if $p == $points[0] && $k == $offsets[0];
            is_deeply(run_hash($helpers, $p, $k), $want, "helper form: seed $seed p [@$p] k [@$k]");
            my $got = run_hash($scalar, $p, $k);
            if (Math::Fractal::Noisemaker::UintMath::IV64()) {
                # The integer form makes no helper calls; compare its bits.
                is($got->{bits}, $want->{bits}, "integer form: seed $seed p [@$p] k [@$k]");
            }
            else {
                is_deeply($got, $want, "seed $seed p [@$p] k [@$k]");
            }
        }
    }
}

# Random lattice points over a wide magnitude range, for every form.
srand(20261203);
for my $seed (0, 7, 4294967295) {
    my %form = (vector => compile_hash($VECTOR, $seed), scalar => compile_hash($SCALAR, $seed),
        helpers => compile_hash($SCALAR_HELPERS, $seed));
    my $mismatch = 0;
    for (1 .. 1000) {
        my @p = map { (rand() - 0.5) * 2**(rand() * 24) } 1 .. 4;
        my @k = map { int(rand(4)) + (rand() < 0.5 ? 0 : 127.1) } 1 .. 4;
        my $want = run_hash($form{vector}, \@p, \@k)->{bits};
        $mismatch++ if run_hash($form{scalar}, \@p, \@k)->{bits} ne $want
            || run_hash($form{helpers}, \@p, \@k)->{bits} ne $want;
    }
    is($mismatch, 0, "random lattice points match the vector hash (seed $seed)");
}

my $kernel = File::Spec->catfile(
    Math::Fractal::Noisemaker::Transpiler::Build::bundle_dir(),
    'kernels', 'perl', 'synth3d__noise3d__precompute.pl',
);
open my $fh, '<:raw', $kernel or die "cannot read $kernel: $!\n";
my $source = do { local $/; <$fh> };
close $fh;
is(scalar(() = $source =~ /\Q$SCALAR\E/g), 1, 'the bundled Noise3D kernel carries the scalar hash');
unlike($source, qr/\Q$VECTOR\E/, 'the bundled Noise3D kernel no longer carries the vector hash');
unlike($SCALAR, qr/->copy\(|construct\(4|swizzle\(/, 'the scalar hash builds no vectors');

is(Math::Fractal::Noisemaker::Transpiler::Build::_scalarize_noise4d_hash('synth3d/noise3d:precompute', "x\n$VECTOR"),
    "x\n$SCALAR", 'the build lowers the emitted vector hash');
ok(!eval { Math::Fractal::Noisemaker::Transpiler::Build::_scalarize_noise4d_hash('synth3d/noise3d:precompute', "x\n"); 1 },
    'the build stops when the emitted hash changes');
like($@, qr/hash4 changed/, 'the build names the changed hash');
is(Math::Fractal::Noisemaker::Transpiler::Build::_scalarize_noise4d_hash('synth/noise:noise', "x\n$VECTOR"),
    "x\n$VECTOR", 'other kernels keep their emitted source');

done_testing;
