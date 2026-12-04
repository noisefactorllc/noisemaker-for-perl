package Math::Fractal::Noisemaker::Runtime;

# CSL/GLSL CPU runtime — the vector-math core that transpiled kernels call.
#
# Faithful port of the (parity-proven) Python runtime, itself a port of
# noisemaker-cpu src/csl/runtime.js + glsl-runtime.js semantics. The float
# model that achieved 167/167 byte-parity is baked in:
#
# - Scalars are Perl NVs (float64). Scalar arithmetic accumulates raw f64,
#   rounded to float32 only at boundaries.
# - Vectors are plain arrayrefs. binary/unary DEFER float32 rounding (raw
#   f64 element math), and every consumption boundary — swizzle, dot,
#   component_wise, assign_swizzle, texture, construct, the output stage —
#   snaps to f32. This mirrors JS, which evaluates a whole component
#   expression in float64 and rounds once when storing into a Float32Array.
#   Per-op rounding double-rounds and accumulates sub-ULP error (the bug
#   that broke wormhole in the Python port until fixed).
# - Integer vectors are arrayrefs blessed into ...::Runtime::IVec so int-ness
#   survives swizzles and copies (uvec hash seeds keep full precision).
# - float32 rounding is pack/unpack('f') (Perl has no native float32).
# - Screen-space derivatives use the FINE 2x2-quad record/replay model.

use strict;
use warnings;
use Scalar::Util ();
use POSIX ();
use Config ();

use Math::Fractal::Noisemaker::UintMath qw(
    u32 umul uadd usub ushl ushr uand uor uxor fdiv
);
use Math::Fractal::Noisemaker::Sampler ();
use Math::Fractal::Noisemaker::MetalDivision ();

use constant _U32 => 0xFFFFFFFF;

my $IV64_RUNTIME = ($Config::Config{ivsize} >= 8) ? 1 : 0;

my $INF = 9**9**9;
my $NAN = $INF - $INF;
my $PI  = 3.141592653589793;

# Callable both as a plain function f32($x) and as the kernel-facing method
# $rt->f32($x) (the first arg is the blessed runtime in that case).
sub f32 { unpack('f', pack('f', ref $_[0] ? $_[1] : $_[0])) }

# Signed 32-bit reinterpretation of an integer value (wrap mod 2^32 into
# [-2^31, 2^31)). On a 32-bit-IV perl the + 2^31 intermediate can leave the
# IV range (Perl then corrupts the bitwise mask through an NV), so that build
# reduces with POSIX::fmod (exact in float64) instead.
sub _s32 {
    if ($IV64_RUNTIME) {
        return ((int($_[0]) + 0x80000000) & _U32) - 0x80000000;
    }
    my $m = POSIX::fmod(int($_[0]), 4294967296.0);
    $m += 4294967296.0 if $m < 0;
    $m -= 4294967296.0 if $m >= 2147483648.0;
    return $m;
}

# Arithmetic (sign-filling) right shift for an int32 operand. On 64-bit-IV
# builds Perl's logical >> over the 64-bit UV keeps the low 32 bits equal to
# the arithmetic result, so the raw operator works with _s32. On 32-bit-IV
# builds the 32-bit UV drops the shifted-in top bits, so shift with an exact
# floor division by 2^n instead (both operands are int32, so the NV quotient
# is exact and its floor matches the arithmetic shift).
sub _arithmetic_shr {
    my ($a, $b) = @_;
    my $n = $b & 31;
    return $a >> $n if $IV64_RUNTIME;
    return POSIX::floor($a / (2**$n));
}

sub _is_vec { ref $_[0] eq 'ARRAY' || ref $_[0] eq 'Math::Fractal::Noisemaker::Runtime::IVec' }
sub _is_ivec { ref $_[0] eq 'Math::Fractal::Noisemaker::Runtime::IVec' }

sub _ivec { bless [@{ $_[0] }], 'Math::Fractal::Noisemaker::Runtime::IVec' }

# Snap a float vector to f32 at a storage/consumption boundary. Int vectors
# pass through unchanged.
sub _snap32 {
    my ($v) = @_;
    return $v unless _is_vec($v);
    return $v if _is_ivec($v);
    return [map { f32($_) } @$v];
}

# ---- construction ----

sub new {
    my ($class) = @_;
    return bless {
        _deriv_mode  => undef,    # undef | 'record' | 'replay'
        _deriv_log   => [],
        _deriv_diffs => undef,
        _deriv_i     => 0,
        # Per-render stdlib overrides (CPU adapters replace e.g. sin with a
        # range-reduced variant): name -> coderef(@args) returning the value.
        stdlib_override => {},
    }, $class;
}

sub begin_pixel { }

# ---- screen-space derivatives (2x2-quad record/replay) ----

sub deriv_reset {
    my ($self, $mode, $diffs) = @_;
    $self->{_deriv_mode}  = $mode;
    $self->{_deriv_i}     = 0;
    $self->{_deriv_log}   = [];
    $self->{_deriv_diffs} = $diffs;
}

sub deriv_log { $_[0]{_deriv_log} }

sub _zero_like {
    my ($v) = @_;
    return 0.0 unless _is_vec($v);
    return [(0.0) x scalar @$v];
}

sub _deriv {
    my ($self, $op, $v) = @_;
    my $mode = $self->{_deriv_mode} || '';
    if ($mode eq 'record') {
        # Recorded values snap to f32 — the reference records into a
        # Float32Array (numpy F32 array in the Python port); recording raw
        # deferred f64 would double-round differently in deriv_fine.
        push @{ $self->{_deriv_log} }, [$op, _is_vec($v) ? [map { f32($_) } @$v] : $v + 0];
        $self->{_deriv_i}++;
        return _zero_like($v);
    }
    if ($mode eq 'replay') {
        my $d;
        if ($self->{_deriv_i} < @{ $self->{_deriv_diffs} }) {
            $d = $self->{_deriv_diffs}[ $self->{_deriv_i} ]{$op};
        }
        else {
            $d = _zero_like($v);
        }
        $self->{_deriv_i}++;
        return $d;
    }
    return _zero_like($v);
}

sub dFdx   { $_[0]->_deriv('dFdx',   $_[1]) }
sub dFdy   { $_[0]->_deriv('dFdy',   $_[1]) }
sub fwidth { $_[0]->_deriv('fwidth', $_[1]) }

# Per-pixel FINE screen-space derivatives, matching the reference engine's
# wrapDerivatives: dFdx uses the pixel's own row (chosen by y-parity), dFdy
# its own column (x-parity). `lanes` are the 4 recorded quad-corner logs in
# [LL, LR, UL, UR] order (lower/upper x left/right, bottom-left space).
sub deriv_fine {
    my ($self, $lanes, $x_parity, $y_parity) = @_;
    my ($left, $right)  = ($lanes->[ $y_parity * 2 ], $lanes->[ $y_parity * 2 + 1 ]);
    my ($bottom, $top)  = ($lanes->[$x_parity],       $lanes->[ $x_parity + 2 ]);
    my $n = 0;
    for ($left, $right, $bottom, $top) { $n = @$_ if @$_ > $n }
    my @diffs;
    for my $i (0 .. $n - 1) {
        my $lv = $i < @$left   ? $left->[$i][1]   : 0.0;
        my $rv = $i < @$right  ? $right->[$i][1]  : $lv;
        my $bv = $i < @$bottom ? $bottom->[$i][1] : 0.0;
        my $tv = $i < @$top    ? $top->[$i][1]    : $bv;
        my ($xd, $yd, $wd);
        if (!_is_vec($lv) && !_is_vec($rv) && !_is_vec($bv) && !_is_vec($tv)) {
            $xd = f32($rv - $lv);
            $yd = f32($tv - $bv);
            $wd = f32(abs($xd) + abs($yd));
        }
        else {
            my $w = 0;
            for ($lv, $rv, $bv, $tv) { $w = @$_ if _is_vec($_) && @$_ > $w }
            my (@xdv, @ydv, @wdv);
            for my $k (0 .. $w - 1) {
                my $l = _is_vec($lv) ? $lv->[$k] : $lv;
                my $r = _is_vec($rv) ? $rv->[$k] : $rv;
                my $b = _is_vec($bv) ? $bv->[$k] : $bv;
                my $t = _is_vec($tv) ? $tv->[$k] : $tv;
                my $x = f32($r - $l);
                my $y = f32($t - $b);
                push @xdv, $x;
                push @ydv, $y;
                push @wdv, f32(abs($x) + abs($y));
            }
            ($xd, $yd, $wd) = (\@xdv, \@ydv, \@wdv);
        }
        push @diffs, { dFdx => $xd, dFdy => $yd, fwidth => $wd };
    }
    return \@diffs;
}

# ---- literals ----

sub f { f32($_[1]) }    # float literal
sub i { int($_[1]) }    # int literal

# ---- construction of vectors ----

# Build a vecN (width>1) or scalar (width==1) from scalars/vectors. One
# scalar arg splats. Otherwise components are flattened in order and
# truncated to exactly `width`. base int/uint builds an IVec (values kept
# exact, not float32-rounded).
# Truncate-and-wrap an int component via u32 (Perl int() saturates past
# IV_MAX where GLSL/JS wrap mod 2^32); _s32 restores the sign.
sub _wrap_int { _s32(Math::Fractal::Noisemaker::UintMath::u32($_[0])) }

sub construct {
    # A scalar built from one plain scalar is the most frequent construct in
    # the per-pixel path. These cases return what the general path below
    # returns for the same arguments.
    if ($_[1] == 1 && @_ <= 4 && defined $_[2] && !ref $_[2]) {
        if (@_ == 3) {
            return f32($_[2]) if $_[2] ne 'int' && $_[2] ne 'uint';
        }
        elsif (defined $_[3] && !ref $_[3]) {
            return _wrap_int($_[2]) if $_[3] eq 'int';
            return Math::Fractal::Noisemaker::UintMath::u32($_[2]) if $_[3] eq 'uint';
        }
    }
    my ($self, $width, @rest) = @_;
    # The codegen appends the base tag ('int'/'uint') as a literal trailing
    # string argument only for integer constructs; floats pass no tag.
    my $base = 'float';
    if (@rest && defined $rest[-1] && !ref $rest[-1] && ($rest[-1] eq 'int' || $rest[-1] eq 'uint')) {
        $base = pop @rest;
    }
    my @supplied = grep { defined } @rest;
    if ($base eq 'int' || $base eq 'uint') {
        my $wrap = $base eq 'uint'
            ? \&Math::Fractal::Noisemaker::UintMath::u32
            : \&_wrap_int;
        if (@supplied == 1 && !_is_vec($supplied[0]) && $width > 1) {
            my $iv = $wrap->($supplied[0]);
            return bless [($iv) x $width], 'Math::Fractal::Noisemaker::Runtime::IVec';
        }
        my @ivals;
        for my $c (@supplied) {
            if (_is_vec($c)) { push @ivals, map { $wrap->($_) } @$c }
            else             { push @ivals, $wrap->($c) }
        }
        return defined $ivals[0] ? $ivals[0] : 0 if $width == 1;
        push @ivals, (0) x ($width - @ivals) if @ivals < $width;
        return bless [@ivals[0 .. $width - 1]], 'Math::Fractal::Noisemaker::Runtime::IVec';
    }
    if ($width == 1) {
        my $c = $supplied[0];
        die "construct(1) requires a component\n" unless defined $c;
        return f32(_is_vec($c) ? $c->[0] : $c);
    }
    if (@supplied == 1 && !_is_vec($supplied[0])) {
        my $v = f32($supplied[0]);
        return [($v) x $width];
    }
    my @vals;
    for my $c (@supplied) {
        if (_is_vec($c)) { push @vals, map { f32($_) } @$c }
        else             { push @vals, f32($c) }
    }
    die "construct($width) with no components\n" unless @vals;
    if (@vals < $width) {    # pad by repeating last (defensive)
        push @vals, ($vals[-1]) x ($width - @vals);
    }
    return [@vals[0 .. $width - 1]];
}

# A float vector constructor that is an operand of fused arithmetic. The
# oracle's JS substitutes each component expression into the arithmetic
# (`vec3(a, b, c) / eps` is `[(a) / eps, ...]`), so the components stay raw
# until the fused result is stored.
sub construct_raw {
    my ($self, $width, @rest) = @_;
    return [($rest[0]) x $width] if @rest == 1 && !_is_vec($rest[0]);
    my @vals = map { _is_vec($_) ? @$_ : $_ } @rest;
    die "construct_raw($width) with no components\n" unless @vals;
    push @vals, ($vals[-1]) x ($width - @vals) if @vals < $width;
    return [@vals[0 .. $width - 1]];
}

# Pass-by-value copy of a function argument, coerced to the DECLARED
# parameter's element type. Float params force float32 (GLSL implicit
# conversion at the call boundary); int/uint params stay integer so a uvecN
# hash seed keeps full precision.
# A new array holding the same components: breaks aliasing without rounding.
sub fresh {
    my ($self, $vec) = @_;
    return $vec unless _is_vec($vec);
    return Scalar::Util::blessed($vec) ? bless([@$vec], ref $vec) : [@$vec];
}

sub copy {
    my ($self, $vec, $base) = @_;
    return f32($vec) unless _is_vec($vec);
    if (defined $base && ($base eq 'int' || $base eq 'uint')) {
        return bless [map { int $_ } @$vec], 'Math::Fractal::Noisemaker::Runtime::IVec';
    }
    return [map { f32($_) } @$vec];
}

# ---- swizzles ----

my %SWIZZLE = (
    x => 0, y => 1, z => 2, w => 3,
    r => 0, g => 1, b => 2, a => 3,
    s => 0, t => 1, p => 2, q => 3,
);

# Swizzle strings recur constantly in kernel code (x, xyz, rgb...); cache the
# parsed index arrays so the hot per-pixel path avoids split/map every call.
my %SWIZZLE_IDX = ();
sub _swizzle_idx {
    my ($sw) = @_;
    my $idx = $SWIZZLE_IDX{$sw};
    return $idx if $idx;
    die "invalid swizzle '$sw'\n"
        unless length($sw) && !grep { !exists $SWIZZLE{$_} } split //, $sw;
    return $SWIZZLE_IDX{$sw} = [map { $SWIZZLE{$_} } split //, $sw];
}

sub swizzle {
    my ($self, $vec, $sw) = @_;
    # One component: the same read as the general path below.
    my $i = $SWIZZLE{$sw};
    if (defined $i) {
        return int($vec->[$i]) if ref $vec eq 'Math::Fractal::Noisemaker::Runtime::IVec';
        return f32($vec->[$i]);
    }
    my $idx = _swizzle_idx($sw);
    if (_is_ivec($vec)) {
        return int($vec->[ $idx->[0] ]) if @$idx == 1;
        return bless [@{$vec}[@$idx]], 'Math::Fractal::Noisemaker::Runtime::IVec';
    }
    # JS reads a stored f32 element (binary defers the round).
    return f32($vec->[ $idx->[0] ]) if @$idx == 1;
    return [map { f32($vec->[$_]) } @$idx];
}

# Copy-on-write with GLSL value semantics; the emitted
# `$obj = $rt->assign_swizzle($obj, ...)` rebinds obj to this fresh copy.
# A stored vector is f32 in JS; snap the base and the assigned value.
sub assign_swizzle {
    my ($self, $vec, $sw, $value) = @_;
    my $idx = _swizzle_idx($sw);
    my $v;
    if (_is_ivec($vec)) {
        $v = bless [@$vec], 'Math::Fractal::Noisemaker::Runtime::IVec';
        if (_is_vec($value)) {
            my @val = @$value;
            $v->[ $idx->[$_] ] = int $val[$_] for 0 .. $#$idx;
        }
        else {
            $v->[$_] = int $value for @$idx;
        }
        return $v;
    }
    $v = [map { f32($_) } @$vec];
    if (_is_vec($value)) {
        my @val = map { f32($_) } @$value;
        $v->[ $idx->[$_] ] = $val[$_] for 0 .. $#$idx;
    }
    else {
        # Scalar writes snap too — the store is into f32 storage (numpy's
        # float32 dtype / JS's Float32Array both round scalar assignments).
        my $sv = f32($value);
        $v->[$_] = $sv for @$idx;
    }
    return $v;
}

# ---- operators ----

sub _bc2 {
    my ($fn, $a, $b) = @_;
    if (_is_vec($a)) {
        if (_is_vec($b)) { return [map { $fn->($a->[$_], $b->[$_]) } 0 .. $#$a] }
        return [map { $fn->($_, $b) } @$a];
    }
    if (_is_vec($b)) { return [map { $fn->($a, $_) } @$b] }
    return $fn->($a, $b);
}

my %BIN_FN = (
    '+' => sub { $_[0] + $_[1] },
    '-' => sub { $_[0] - $_[1] },
    '*' => sub { $_[0] * $_[1] },
    '/' => sub { fdiv($_[0], $_[1]) },
    '%' => sub { $_[1] == 0 ? $NAN : POSIX::fmod($_[0], $_[1]) },
);

my %LOGICAL_OP = map { $_ => 1 } ('==', '!=', '<', '>', '<=', '>=', '&&', '||');
my %BITWISE_OP = map { $_ => 1 } ('&', '|', '^', '<<', '>>');

sub binary {
    my ($self, $op, $a, $b, $width, $base) = @_;
    return _logical($op, $a, $b) if $LOGICAL_OP{$op};
    $base = 'float' unless defined $base;
    if ($base eq 'int' || $base eq 'uint' || $BITWISE_OP{$op}) {
        my $ib = $base eq 'uint' ? 'uint' : 'int';
        # JS-native uint lowering for the Transpiler::Codegen
        # %UNTRUNCATED_INT_DIVISION effects: their kernels run the oracle's
        # transpiled JS, whose scalar uint bitwise ops coerce through ToInt32
        # (arithmetic >>, signed ^, signed %) instead of GLSL's logical u32
        # semantics. Set per kernel via `local $rt->{js_native_ints} = 1`.
        return _js_uint_binary($op, $a, $b) if $ib eq 'uint' && $self->{js_native_ints};
        return _int_binary($op, $a, $b, $ib);
    }
    # Float path: compute raw f64 and DEFER the f32 rounding to the
    # consumption boundaries (see module header). The op closures live in a
    # package table — the per-pixel hot path must not allocate a sub per call.
    # +, - and * evaluate the table's expressions inline, in _bc2's operand
    # order and shapes, to save a sub call per component.
    if ($op eq '+' || $op eq '-' || $op eq '*') {
        if (!ref $a && !ref $b) {
            return $op eq '+' ? $a + $b : $op eq '-' ? $a - $b : $a * $b;
        }
        my ($av, $bv) = (_is_vec($a), _is_vec($b));
        if ($av && $bv) {
            return $op eq '+' ? [map { $a->[$_] + $b->[$_] } 0 .. $#$a]
                 : $op eq '-' ? [map { $a->[$_] - $b->[$_] } 0 .. $#$a]
                 :              [map { $a->[$_] * $b->[$_] } 0 .. $#$a];
        }
        if ($av) {
            return $op eq '+' ? [map { $_ + $b } @$a] : $op eq '-' ? [map { $_ - $b } @$a] : [map { $_ * $b } @$a];
        }
        if ($bv) {
            return $op eq '+' ? [map { $a + $_ } @$b] : $op eq '-' ? [map { $a - $_ } @$b] : [map { $a * $_ } @$b];
        }
        return $op eq '+' ? $a + $b : $op eq '-' ? $a - $b : $a * $b;
    }
    my $fn = $BIN_FN{$op} or die "unsupported binary op '$op'\n";
    return _bc2($fn, $a, $b);
}

sub _int_binary {
    my ($op, $a, $b, $base) = @_;
    if (!_is_vec($a) && !_is_vec($b)) {
        return _int_scalar($op, int($a), int($b), $base);
    }
    my $r = _bc2(sub { _int_scalar($op, int($_[0]), int($_[1]), $base) }, $a, $b);
    return bless $r, 'Math::Fractal::Noisemaker::Runtime::IVec';
}

# JS-native scalar uint lowering (see binary()). Only the ops whose JS form
# actually diverges from the GLSL u32 semantics are special-cased; +, -, * and
# & keep the u32 wrapping because every consumer in these kernels re-coerces
# through ToInt32, where the wrapped bits are identical to the raw float64
# product's. Vector operands fall back to the plain uint path (no such site
# exists in the affected kernels).
sub _js_uint_binary {
    my ($op, $a, $b) = @_;
    if (_is_vec($a) || _is_vec($b)) {
        return _int_binary($op, $a, $b, 'uint');
    }
    my $sa = _s32(Math::Fractal::Noisemaker::UintMath::u32($a));
    my $sb = _s32(Math::Fractal::Noisemaker::UintMath::u32($b));
    return _s32(uxor($sa, $sb))           if $op eq '^';
    return _s32(_arithmetic_shr($sa, $sb)) if $op eq '>>';
    return $sb ? ($sa - $sb * int($sa / $sb)) : 0 if $op eq '%';
    return _int_scalar($op, $sa, $sb, 'uint');
}

sub _int_scalar {
    my ($op, $a, $b, $base) = @_;
    if ($base eq 'uint') {
        if ($IV64_RUNTIME) {
            $a &= _U32;
            $b &= _U32;
            # The operands are now uint32 values in 64-bit IVs, where the
            # UintMath helpers below compute exactly these expressions.
            return ($a + $b) & _U32 if $op eq '+';
            return ($a - $b) & _U32 if $op eq '-';
            return ((($a & 0xFFFF) * $b) + ((((($a >> 16) & 0xFFFF) * $b) & 0xFFFF) << 16)) & _U32
                if $op eq '*';
            return $a & $b if $op eq '&';
            return $a | $b if $op eq '|';
            return $a ^ $b if $op eq '^';
            return ($a << ($b & 0x1F)) & _U32 if $op eq '<<';
            return ($a >> ($b & 0x1F)) & _U32 if $op eq '>>';
        }
        else {
            # A 32-bit-IV perl cannot apply the bitmask to a value at or
            # above 2^32 (the NV no longer converts losslessly), so reduce
            # through the uint helpers' exact modulo path instead.
            $a = Math::Fractal::Noisemaker::UintMath::u32($a);
            $b = Math::Fractal::Noisemaker::UintMath::u32($b);
        }
        return uadd($a, $b) if $op eq '+';
        return usub($a, $b) if $op eq '-';
        return umul($a, $b) if $op eq '*';
        return uand($a, $b) if $op eq '&';
        return uor($a, $b)  if $op eq '|';
        return uxor($a, $b) if $op eq '^';
        return ushl($a, $b) if $op eq '<<';
        return ushr($a, $b) if $op eq '>>';
        return $b ? int($a / $b) : 0 if $op eq '/';
        return $b ? $a % $b : 0       if $op eq '%';
        die "unsupported uint op '$op'\n";
    }
    return _s32($a + $b) if $op eq '+';
    return _s32($a - $b) if $op eq '-';
    return _s32($a * $b) if $op eq '*';
    return _s32($a & $b) if $op eq '&';
    return _s32($a | $b) if $op eq '|';
    return _s32($a ^ $b) if $op eq '^';
    return _s32($a << ($b & 31)) if $op eq '<<';
    if ($op eq '>>') {
        # Arithmetic (sign-filling) shift; see _arithmetic_shr for why the
        # raw Perl operator is only correct on 64-bit-IV builds.
        return _s32(_arithmetic_shr($a, $b));
    }
    if ($op eq '/') { return $b ? _s32(int($a / $b)) : 0 }
    if ($op eq '%') { return $b ? _s32($a - $b * int($a / $b)) : 0 }
    die "unsupported int op '$op'\n";
}

sub _truthy {
    my ($v) = @_;
    return scalar grep { $_ } @$v if _is_vec($v);
    return $v ? 1 : 0;
}

sub _logical {
    my ($op, $a, $b) = @_;
    if ($op eq '==' || $op eq '!=') {
        # JS loose equality with the JSON-cloned null uniform: null == null is
        # true, null == any number is false (unlike Perl's numeric 0 == 0).
        my $an = ref($a) eq 'Math::Fractal::Noisemaker::DSL::JsonNull';
        my $bn = ref($b) eq 'Math::Fractal::Noisemaker::DSL::JsonNull';
        if ($an || $bn) {
            my $eq = $an && $bn ? 1 : 0;
            return $op eq '==' ? $eq : 1 - $eq;
        }
        if (_is_vec($a) || _is_vec($b)) {
            my $all_eq = 1;
            my $n = _is_vec($a) ? scalar @$a : scalar @$b;
            for my $i (0 .. $n - 1) {
                my $x = _is_vec($a) ? $a->[$i] : $a;
                my $y = _is_vec($b) ? $b->[$i] : $b;
                $all_eq = 0, last if $x != $y;
            }
            return $op eq '==' ? $all_eq : (1 - $all_eq);
        }
        return $op eq '==' ? ($a == $b ? 1 : 0) : ($a != $b ? 1 : 0);
    }
    # Ordering comparisons are scalar-only (the codegen routes vector
    # comparisons to lessThan/greaterThan/...). Comparing arrayrefs here
    # would silently compare addresses — fail loudly instead.
    die "scalar relational '$op' applied to a vector\n" if _is_vec($a) || _is_vec($b);
    return ($a < $b  ? 1 : 0) if $op eq '<';
    return ($a > $b  ? 1 : 0) if $op eq '>';
    return ($a <= $b ? 1 : 0) if $op eq '<=';
    return ($a >= $b ? 1 : 0) if $op eq '>=';
    return ((_truthy($a) && _truthy($b)) ? 1 : 0) if $op eq '&&';
    return ((_truthy($a) || _truthy($b)) ? 1 : 0) if $op eq '||';
    die "unsupported logical op '$op'\n";
}

sub unary {
    my ($self, $op, $a, $width) = @_;
    if ($op eq '-') {
        # Defer f32 rounding for vectors (negation is exact); scalars stay f64.
        return -$a unless _is_vec($a);
        return [map { -$_ } @$a];
    }
    return (_truthy($a) ? 0 : 1) if $op eq '!';
    return $a if $op eq '+';
    die "unsupported unary op '$op'\n";
}

# ---- component-wise builtins ----

sub _sign { my $x = $_[0]; return $x if $x != $x; return $x > 0 ? 1.0 : $x < 0 ? -1.0 : 0.0 }
sub _safe_sqrt { my $x = $_[0]; return $NAN if $x != $x || $x < 0; return sqrt $x }
sub _safe_log {
    my $x = $_[0];
    return $NAN  if $x != $x || $x < 0;
    return -$INF if $x == 0;
    return log $x;
}
sub _nmin { my ($a, $b) = @_; return $NAN if $a != $a || $b != $b; $a < $b ? $a : $b }
sub _nmax { my ($a, $b) = @_; return $NAN if $a != $a || $b != $b; $a > $b ? $a : $b }
sub _pow {
    my ($x, $y) = @_;
    my $r = eval { $x**$y };
    return defined $r ? $r : $NAN;
}
sub _clampf { my ($x, $lo, $hi) = @_; _nmin(_nmax($x, $lo), $hi) }
sub _mixf { my ($a, $b, $t) = @_; $a * (1.0 - $t) + $b * $t }
sub _smoothstepf {
    my ($e0, $e1, $x) = @_;
    # IEEE zero-width band: e0==e1 yields nan/inf like JS, clamp resolves it.
    my $t = _clampf(fdiv($x - $e0, $e1 - $e0), 0.0, 1.0);
    return $t * $t * (3.0 - 2.0 * $t);
}
sub _glsl_modf {
    my ($x, $y) = @_;
    my $q = fdiv($x, $y);
    return $NAN if $q != $q;
    return $x - $y * POSIX::floor($q);
}

my %COMPONENT = (
    abs         => sub { abs $_[0] },
    isnan       => sub { $_[0] != $_[0] ? 1.0 : 0.0 },
    floor       => sub { POSIX::floor($_[0]) },
    ceil        => sub { POSIX::ceil($_[0]) },
    fract       => sub { $_[0] - POSIX::floor($_[0]) },
    sign        => \&_sign,
    sqrt        => \&_safe_sqrt,
    inversesqrt => sub { fdiv(1.0, _safe_sqrt($_[0])) },
    sin         => sub { sin $_[0] },
    cos         => sub { cos $_[0] },
    tan         => sub { POSIX::tan($_[0]) },
    asin        => sub { POSIX::asin($_[0]) },
    acos        => sub { POSIX::acos($_[0]) },
    atan        => sub { POSIX::atan($_[0]) },    # native libm atan, matching Math.atan/np.arctan
    sinh        => sub { POSIX::sinh($_[0]) },
    cosh        => sub { POSIX::cosh($_[0]) },
    tanh        => sub { POSIX::tanh($_[0]) },
    exp         => sub { exp $_[0] },
    log         => \&_safe_log,
    exp2        => sub { 2**$_[0] },              # the JS oracle uses Math.pow(2, x) too
    log2        => sub { POSIX::log2($_[0]) },    # native libm log2 (log(x)/log(2) differs ~1 ULP often)
    radians     => sub { $_[0] * ($PI / 180.0) },
    degrees     => sub { $_[0] * (180.0 / $PI) },
    min         => \&_nmin,
    max         => \&_nmax,
    pow         => \&_pow,
    clamp       => \&_clampf,
    mix         => \&_mixf,
    step        => sub { $_[1] < $_[0] ? 0.0 : 1.0 },
    smoothstep  => \&_smoothstepf,
    mod         => \&_glsl_modf,
    trunc       => sub { POSIX::trunc($_[0]) },
    round       => sub { POSIX::floor($_[0] + 0.5) },
);

my %RELATIONAL = (
    lessThan         => sub { $_[0] < $_[1] ? 1 : 0 },
    lessThanEqual    => sub { $_[0] <= $_[1] ? 1 : 0 },
    greaterThan      => sub { $_[0] > $_[1] ? 1 : 0 },
    greaterThanEqual => sub { $_[0] >= $_[1] ? 1 : 0 },
    equal            => sub { $_[0] == $_[1] ? 1 : 0 },
    notEqual         => sub { $_[0] != $_[1] ? 1 : 0 },
);

sub _bcn {
    my ($fn, @args) = @_;
    my $w;
    for (@args) { $w = scalar @$_ if _is_vec($_) && !defined $w }
    return $fn->(@args) unless defined $w;
    my @out;
    for my $i (0 .. $w - 1) {
        push @out, $fn->(map { _is_vec($_) ? $_->[$i] : $_ } @args);
    }
    return \@out;
}

sub component_wise {
    my ($self, $name, @args) = @_;
    my $ov = $self->{stdlib_override}{$name};
    return $ov->(@args) if $ov;
    if ($name eq 'atan' && @args == 2) {    # atan(y, x) -> atan2
        my $r = _bcn(sub { atan2($_[0], $_[1]) }, @args);
        return _is_vec($r) ? [map { f32($_) } @$r] : f32($r);
    }
    if (my $rel = $RELATIONAL{$name}) {     # lessThan/equal/... -> bvec
        my ($a, $b) = map { _snap32($_) } @args;
        my $r = _bcn($rel, $a, $b);
        return _is_vec($r) ? $r : [$r];
    }
    if ($name eq 'any') { return _truthy($args[0]) ? 1 : 0 }
    if ($name eq 'all') {
        my $v = $args[0];
        return ($v ? 1 : 0) unless _is_vec($v);
        for (@$v) { return 0 unless $_ }
        return 1;
    }
    if ($name eq 'not') {
        my $v = $args[0];
        return ($v ? 0 : 1) unless _is_vec($v);
        return [map { $_ ? 0 : 1 } @$v];
    }
    # Snap vector args to f32 first (JS applies these to stored Float32Array
    # values), then compute in float64 and round the result to f32.
    my $fn = $COMPONENT{$name} or die "unsupported builtin '$name'\n";
    if (!grep { ref } @args) {
        # Plain scalars: no snapping, and _bcn would call $fn once on them.
        my $r = $fn->(@args);
        return _is_vec($r) ? [map { f32($_) } @$r] : f32($r);
    }
    my @snapped = map { _is_vec($_) ? _snap32($_) : $_ } @args;
    my $r = _bcn($fn, @snapped);
    return _is_vec($r) ? [map { f32($_) } @$r] : f32($r);
}

sub metal_divide {
    my ($self, $a, $b) = @_;
    return _bcn(\&Math::Fractal::Noisemaker::MetalDivision::divide, $a, $b);
}

# ---- Apple M4 Metal trig and rotate2D FMA lowering ----
#
# Bit-exact port of noisemaker-for-cpu src/csl/glsl-runtime.js metalQuarterTurn
# Sin/metalQuarterTurnCos/metalRotateMat2Vec2 (844c436): Apple Metal's fast-math
# sin/cos lowering — a multi-term float32 FMA quarter-turn reduction followed by
# the hardware sin_pt_2 product — and the FMA matrix-schedule 2x2 rotation.
# Math.sin calls go through JsTrig (bit-exact V8 fdlibm), since the oracle
# evaluates them with JavaScript Math.sin.

my $_TWO_OVER_PI     = 2 / $PI;
my $_TWO_OVER_PI_HI  = f32($_TWO_OVER_PI);
my $_TWO_OVER_PI_LO  = f32($_TWO_OVER_PI - $_TWO_OVER_PI_HI);
my $_TWO_OVER_PI_LO2 = f32(($_TWO_OVER_PI - $_TWO_OVER_PI_HI) - $_TWO_OVER_PI_LO);
my $_HALF_PI         = $PI / 2;
my $_UQ0_23_SCALE    = 8388608;
my $_SIN_PT2_BIAS    = 2**-26;

# Smallest positive float32 subnormal, by bit pattern.
my $_F32_MIN_SUBNORMAL = unpack('f<', pack('V', 1));

# Exactly rounded float32 fused multiply-add of float32 operands
# (glsl-runtime.js fma32, error-free transformation + tie-to-even neighbor).
sub _fma32 {
    my ($a, $b, $c) = @_;
    my $product = $a * $b;
    my $sum     = $product + $c;
    my $back    = $sum - $product;
    my $error   = ($product - ($sum - $back)) + ($c - $back);
    my $rounded = f32($sum);
    return $rounded if $error == 0 || $rounded == $sum;
    my $toward_sum = $sum > $rounded ? 1 : -1;
    my $neighbor;
    if ($rounded == 0) {
        $neighbor = $toward_sum * $_F32_MIN_SUBNORMAL;
    }
    else {
        my $bits = unpack('V', pack('f<', $rounded));
        $bits += (($rounded > 0) == ($toward_sum > 0)) ? 1 : -1;
        $neighbor = unpack('f<', pack('V', $bits));
    }
    return $rounded if ($rounded + $neighbor) / 2 != $sum;
    return $error > 0 ? ($rounded > $neighbor ? $rounded : $neighbor)
                      : ($rounded < $neighbor ? $rounded : $neighbor);
}

# glsl-runtime.js metalSinPt2Product: UQ0.23 input truncation and the
# accumulator-biased hardware product.
sub _metal_sin_pt2_product {
    my ($y) = @_;
    return 0.0 if $y == 0;
    my $yq = POSIX::floor($y * $_UQ0_23_SCALE) / $_UQ0_23_SCALE;
    my $quotient = $yq == 0 ? $_HALF_PI
        : Math::Fractal::Noisemaker::JsTrig::js_sin($yq * $_HALF_PI) / $yq;
    return f32($y * f32($quotient - $_SIN_PT2_BIAS));
}

# glsl-runtime.js metalReduceQuarterTurn: x * (2 / pi) - q with the multi-term
# FMA correction when |q| fits UQ0.23.
sub _metal_reduce_quarter_turn {
    my ($value) = @_;
    my $x = f32($value);
    my $q = POSIX::floor($x * $_TWO_OVER_PI + 0.5);    # JS Math.round
    my $t;
    if (abs($q) <= $_UQ0_23_SCALE) {
        $t = _fma32($x, $_TWO_OVER_PI_LO2,
            _fma32($x, $_TWO_OVER_PI_LO, _fma32($x, $_TWO_OVER_PI_HI, -$q)));
    }
    else {
        $t = f32($x * $_TWO_OVER_PI - $q);
    }
    return ($q, $t);
}

sub _is_neg_zero {
    return unpack('V', pack('f<', $_[0])) == 0x80000000 ? 1 : 0;
}

sub metal_sin {
    my ($self, $value) = @_;
    return $NAN if $value != $value || $value == $INF || $value == -$INF;
    return $value if $value == 0;
    my ($q, $t) = _metal_reduce_quarter_turn($value);
    my $quad = (POSIX::fmod($q, 4) + 4) % 4;
    my $ys = abs($t);
    my ($mag, $neg);
    if ($quad % 2 == 1) {
        $mag = _metal_sin_pt2_product(f32(1 - $ys));
        $neg = $quad == 3 ? 1 : 0;
    }
    else {
        $mag = _metal_sin_pt2_product($ys);
        my $t_neg = $t < 0 || ($t == 0 && _is_neg_zero($t)) ? 1 : 0;
        $neg = ($quad == 2 ? 1 : 0) != $t_neg ? 1 : 0;
    }
    return $neg ? -$mag : $mag;
}

sub metal_cos {
    my ($self, $value) = @_;
    return $NAN if $value != $value || $value == $INF || $value == -$INF;
    return 1.0 if $value == 0;
    my ($q, $t) = _metal_reduce_quarter_turn($value);
    my $quad = (POSIX::fmod($q, 4) + 4) % 4;
    my $ys = abs($t);
    my ($mag, $neg);
    if ($quad % 2 == 1) {
        $mag = _metal_sin_pt2_product($ys);
        my $t_neg = $t < 0 || ($t == 0 && _is_neg_zero($t)) ? 1 : 0;
        $neg = ($quad == 1 ? 1 : 0) != $t_neg ? 1 : 0;
    }
    else {
        $mag = _metal_sin_pt2_product(f32(1 - $ys));
        $neg = $quad == 2 ? 1 : 0;
    }
    return $neg ? -$mag : $mag;
}

# glsl-runtime.js metalRotateMat2Vec2: column-major 2x2 rotation multiply with
# Metal's FMA schedule, written back into the uv vector in place.
sub metal_rotate_mat2_vec2 {
    my ($self, $matrix, $uv) = @_;
    my $vx = f32($uv->[0]);
    my $vy = f32($uv->[1]);
    $uv->[0] = _fma32(f32($matrix->[0]), $vx, f32(f32($matrix->[2]) * $vy));
    $uv->[1] = _fma32(f32($matrix->[3]), $vy, f32(f32($matrix->[1]) * $vx));
    return $uv;
}

# ---- texture ----

sub texture {
    my ($self, $sampler, $uv) = @_;
    # A sampler binding that the pass lists no input for reads transparent
    # black (upstream be8ed4cd); a non-Surface binding that exists stays an
    # error (glsl-runtime.js #texture).
    return [0.0, 0.0, 0.0, 0.0] unless defined $sampler;
    die "GLSL texture sampler must be a Surface\n"
        unless Scalar::Util::blessed($sampler) && $sampler->can('data');
    # Sample at f32 coords — JS reads the uv from a stored Float32Array
    # (binary defers the round).
    my $u = f32($uv->[0]);
    my $v = f32($uv->[1]);
    if (($sampler->filter || 'nearest') eq 'linear') {
        return Math::Fractal::Noisemaker::Sampler::sample_bilinear($sampler, $u, $v);
    }
    return Math::Fractal::Noisemaker::Sampler::sample_nearest_texel_bottom_left($sampler, $u, $v);
}

sub texture_size {
    my ($self, $sampler) = @_;
    return [0.0 + $sampler->width, 0.0 + $sampler->height];
}

sub texel_fetch {
    my ($self, $sampler, $coord, $lod) = @_;
    # Unbound sampler reads transparent black; a non-Surface binding that
    # exists stays an error (glsl-runtime.js #texelFetch).
    return [0.0, 0.0, 0.0, 0.0] unless defined $sampler;
    die "GLSL texelFetch sampler must be a Surface\n"
        unless Scalar::Util::blessed($sampler) && $sampler->can('data');
    my ($w, $h) = ($sampler->width, $sampler->height);
    my $x = int($coord->[0]);
    $x = 0 if $x < 0;
    $x = $w - 1 if $x > $w - 1;
    # GL bottom-left origin -> top-down storage row flip (integer texel).
    my $ty = $h - 1 - int($coord->[1]);
    $ty = 0 if $ty < 0;
    $ty = $h - 1 if $ty > $h - 1;
    my $i = ($ty * $w + $x) * 4;
    my $d = $sampler->data;
    return [@{$d}[$i .. $i + 3]];
}

# ---- uint32 / half-float primitives (delegate to bit-exact UintMath) ----

sub pcg3d {
    my ($self, $v) = @_;
    my $r = Math::Fractal::Noisemaker::UintMath::pcg3d([map { int($_) & _U32 } @$v]);
    return bless $r, 'Math::Fractal::Noisemaker::Runtime::IVec';
}

sub hash_uint { Math::Fractal::Noisemaker::UintMath::hash_uint32(int($_[1]) & _U32) }
sub hash_uint_lcg { Math::Fractal::Noisemaker::UintMath::hash_uint_lcg(int($_[1]) & _U32) }

sub float_bits_to_uint { Math::Fractal::Noisemaker::UintMath::float_bits_to_uint(0.0 + $_[1]) }

sub uint_bits_to_float { f32(Math::Fractal::Noisemaker::UintMath::uint_bits_to_float(int($_[1]) & _U32)) }

sub pack_half_2x16 { Math::Fractal::Noisemaker::UintMath::pack_half_2x16([0.0 + $_[1][0], 0.0 + $_[1][1]]) }

sub unpack_half_2x16 {
    my $r = Math::Fractal::Noisemaker::UintMath::unpack_half_2x16(Math::Fractal::Noisemaker::UintMath::u32($_[1]));
    return [map { f32($_) } @$r];
}

sub to_int {
    my ($self, $x) = @_;
    # GLSL int(float) truncates toward zero, then wraps. Route through u32 so
    # huge floats WRAP mod 2^32 (Perl int() saturates at IV_MAX past 2^63).
    # The vector path mirrors the reference's plain int64 cast (no 32-bit wrap).
    return _s32(Math::Fractal::Noisemaker::UintMath::u32($x)) unless _is_vec($x);
    return bless [map { int $_ } @$x], 'Math::Fractal::Noisemaker::Runtime::IVec';
}

sub to_uint {
    my ($self, $x) = @_;
    return Math::Fractal::Noisemaker::UintMath::u32($x) unless _is_vec($x);
    return bless [map { Math::Fractal::Noisemaker::UintMath::u32($_) } @$x],
        'Math::Fractal::Noisemaker::Runtime::IVec';
}

# ---- vector geometry (snap args to f32, dot accumulates per-term f32) ----
#
# NB: this package defines subs named `length`, `f`, and `i` (kernel-facing
# methods). Inside this file, always call the builtins as CORE::length etc.
# if ever needed — a bareword call would resolve to the method.

# The CPU oracle (glsl-runtime.js dot) evaluates a dot product as a fused
# multiply-add chain: GPU backends (ANGLE/Metal) fold a GLSL dot into an FMA
# chain with one f32 rounding per accumulated term, so the oracle rounds each
# term to f32 as it accumulates (f64 products of f32 values are exact, so the
# f64 add keeps the single final rounding of an fma). Mirror that exactly —
# accumulating raw f64 and rounding once at the end diverges on the last ULP
# and flips chaotic hash seed sites (synth3d reaction-diffusion).
sub _dot_raw {
    my ($a, $b) = @_;
    my $s = 0;
    $s = f32($a->[$_] * $b->[$_] + $s) for 0 .. $#$a;
    return $s;
}

sub dot {
    my ($self, $a, $b) = @_;
    return _dot_raw(_snap32($a), _snap32($b));
}

sub length {
    my ($self, $a) = @_;
    # JS length is F32(sqrt(dot)); the dot itself is already f32-rounded
    # per-term above, and the final F32(sqrt) is the single boundary round.
    my $v = _snap32($a);
    return f32(sqrt(_dot_raw($v, $v)));
}

sub distance {
    my ($self, $a, $b) = @_;
    my $av = _snap32($a);
    my $bv = _snap32($b);
    # JS distance is length(subtract(a, b)): the vector subtract rounds each
    # difference to f32, and length is F32(sqrt(f32 dot)).
    my @d = map { f32($av->[$_] - $bv->[$_]) } 0 .. $#$av;
    return f32(sqrt(_dot_raw(\@d, \@d)));
}

sub normalize {
    my ($self, $a) = @_;
    my $v = _snap32($a);
    # JS normalize divides by length(), F32(sqrt(dot)), with the dot itself
    # f32-rounded per-term, exactly as in length().
    my $mag = f32(sqrt(_dot_raw($v, $v)));
    return [(0.0) x scalar @$v] if $mag == 0.0;
    return [map { f32($_ / $mag) } @$v];
}

sub cross {
    my ($self, $a, $b) = @_;
    my ($ax, $ay, $az) = @$a;
    my ($bx, $by, $bz) = @$b;
    return [
        f32($ay * $bz - $az * $by),
        f32($az * $bx - $ax * $bz),
        f32($ax * $by - $ay * $bx),
    ];
}

sub reflect {
    my ($self, $i, $n) = @_;
    my $d = _dot_raw($n, $i);
    return [map { f32($i->[$_] - 2.0 * $d * $n->[$_]) } 0 .. $#$i];
}

sub refract {
    my ($self, $i, $n, $eta) = @_;
    my $e = 0.0 + $eta;
    my $d = _dot_raw($n, $i);
    my $k = 1.0 - $e * $e * (1.0 - $d * $d);
    return [(0.0) x scalar @$i] if $k < 0.0;
    my $c = $e * $d + sqrt($k);
    return [map { f32($e * $i->[$_] - $c * $n->[$_]) } 0 .. $#$i];
}

# ---- matrices (flat, column-major: element [col*N + row]) ----

sub matrix_mult {
    my ($self, $a, $b, $dim) = @_;
    my $n = int $dim;
    my $a_mat = @$a == $n * $n;
    my $b_mat = @$b == $n * $n;
    my @r;
    if ($a_mat && $b_mat) {    # GLSL A*B, both column-major
        for my $i (0 .. $n - 1) {
            for my $j (0 .. $n - 1) {
                my $s = 0;
                $s += $b->[ $i * $n + $_ ] * $a->[ $_ * $n + $j ] for 0 .. $n - 1;
                $r[ $i * $n + $j ] = f32($s);
            }
        }
    }
    elsif ($a_mat) {           # mat * vec
        for my $j (0 .. $n - 1) {
            my $s = 0;
            $s += $b->[$_] * $a->[ $_ * $n + $j ] for 0 .. $n - 1;
            $r[$j] = f32($s);
        }
    }
    else {                     # vec * mat
        for my $i (0 .. $n - 1) {
            my $s = 0;
            $s += $b->[ $i * $n + $_ ] * $a->[$_] for 0 .. $n - 1;
            $r[$i] = f32($s);
        }
    }
    return \@r;
}

sub mat_col {
    my ($self, $mat, $i, $dim) = @_;
    my $n = int $dim;
    my $c = int $i;
    return [map { f32($_) } @{$mat}[ $c * $n .. ($c + 1) * $n - 1 ]];
}

# ---- arrays (GLSL fixed-size arrays -> Perl arrayrefs) ----

sub new_array {
    my ($self, $n, $width) = @_;
    $n = int $n;
    $width = 1 unless defined $width;
    return [(0.0) x $n] if $width <= 1;
    return [map { [(0.0) x $width] } 1 .. $n];
}

sub array {
    my ($self, $elems) = @_;
    return [@$elems];
}

sub bit_not {
    my ($self, $x) = @_;
    return _s32(-int($x) - 1) unless _is_vec($x);
    return bless [map { -int($_) - 1 } @$x], 'Math::Fractal::Noisemaker::Runtime::IVec';
}

package Math::Fractal::Noisemaker::Runtime::IVec;
# Blessed arrayref marking an integer (ivec/uvec) vector.

1;
