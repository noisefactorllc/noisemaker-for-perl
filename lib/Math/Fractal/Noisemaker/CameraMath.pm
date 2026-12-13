package Math::Fractal::Noisemaker::CameraMath;

# Pure right-handed camera matrix math matching noisemaker-for-cpu
# src/runtime/camera-math.js.

use strict;
use warnings;
use Exporter 'import';
use POSIX ();

our @EXPORT_OK = qw(
    deg_to_rad
    mat4_create
    mat4_identity
    mat4_multiply
    mat4_invert
    mat4_perspective
    mat4_frustum
    mat4_look_at
    view_up
    look_at_matrix
    perspective_matrix
    tile_frustum_matrix
    orthographic_matrix
    tile_orthographic_matrix
);

my $PI = 3.141592653589793;

sub _f32 { unpack('f', pack('f', $_[0])) }

sub deg_to_rad { ($_[0] + 0) * $PI / 180.0 }

sub mat4_create { [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1] }

sub mat4_identity {
    my ($out) = @_;
    for my $i (0 .. 15) {
        $out->[$i] = ($i % 5 == 0) ? 1.0 : 0.0;
    }
    return $out;
}

sub mat4_multiply {
    my ($out, $a, $b) = @_;
    my @scratch = (0.0) x 16;
    for my $col (0 .. 3) {
        my $c4 = $col * 4;
        my ($b0, $b1, $b2, $b3) = @{$b}[ $c4 .. $c4 + 3 ];
        for my $row (0 .. 3) {
            $scratch[ $c4 + $row ] =
                $a->[$row] * $b0
                + $a->[ 4 + $row ] * $b1
                + $a->[ 8 + $row ] * $b2
                + $a->[ 12 + $row ] * $b3;
        }
    }
    for my $i (0 .. 15) {
        $out->[$i] = _f32($scratch[$i]);
    }
    return $out;
}

sub mat4_invert {
    my ($out, $a) = @_;
    my @m = (0.0) x 32;
    for my $row (0 .. 3) {
        for my $col (0 .. 7) {
            $m[ $row * 8 + $col ] =
                $col < 4 ? ($a->[ $col * 4 + $row ] + 0.0) : ($col - 4 == $row ? 1.0 : 0.0);
        }
    }
    for my $col (0 .. 3) {
        my $pivot = $col;
        for my $row ($col + 1 .. 3) {
            $pivot = $row if abs($m[ $row * 8 + $col ]) > abs($m[ $pivot * 8 + $col ]);
        }
        return undef unless $m[ $pivot * 8 + $col ];
        if ($pivot != $col) {
            for my $j (0 .. 7) {
                @m[ $pivot * 8 + $j, $col * 8 + $j ] = @m[ $col * 8 + $j, $pivot * 8 + $j ];
            }
        }
        my $factor = $m[ $col * 8 + $col ];
        for my $j (0 .. 7) {
            $m[ $col * 8 + $j ] /= $factor;
        }
        for my $row (0 .. 3) {
            next if $row == $col;
            my $scale = $m[ $row * 8 + $col ];
            for my $j (0 .. 7) {
                $m[ $row * 8 + $j ] -= $scale * $m[ $col * 8 + $j ];
            }
        }
    }
    for my $row (0 .. 3) {
        for my $col (0 .. 3) {
            $out->[ $col * 4 + $row ] = _f32($m[ $row * 8 + $col + 4 ]);
        }
    }
    return $out;
}

sub mat4_perspective {
    my ($out, $fovy, $aspect, $near, $far) = @_;
    my $f = 1.0 / POSIX::tan($fovy / 2.0);
    @$out = (0.0) x 16;
    $out->[0]  = _f32($f / $aspect);
    $out->[5]  = _f32($f);
    $out->[11] = _f32(-1.0);
    my $inf = 9**9**9;
    if (defined $far && abs($far) != $inf) {
        my $inv = 1.0 / ($near - $far);
        $out->[10] = _f32(($far + $near) * $inv);
        $out->[14] = _f32(2.0 * $far * $near * $inv);
    }
    else {
        $out->[10] = _f32(-1.0);
        $out->[14] = _f32(-2.0 * $near);
    }
    return $out;
}

sub mat4_frustum {
    my ($out, $left, $right, $bottom, $top, $near, $far) = @_;
    my $rl = 1.0 / ($right - $left);
    my $tb = 1.0 / ($top - $bottom);
    my $nf = 1.0 / ($near - $far);
    @$out = (0.0) x 16;
    $out->[0]  = _f32(2.0 * $near * $rl);
    $out->[5]  = _f32(2.0 * $near * $tb);
    $out->[8]  = _f32(($right + $left) * $rl);
    $out->[9]  = _f32(($top + $bottom) * $tb);
    $out->[10] = _f32(($far + $near) * $nf);
    $out->[11] = _f32(-1.0);
    $out->[14] = _f32(2.0 * $far * $near * $nf);
    return $out;
}

sub mat4_look_at {
    my ($out, $eye, $center, $up) = @_;
    my ($ex, $ey, $ez) = map { $_ + 0.0 } @{$eye}[0 .. 2];
    my ($cx, $cy, $cz) = map { $_ + 0.0 } @{$center}[0 .. 2];
    my ($ux, $uy, $uz) = map { $_ + 0.0 } @{$up}[0 .. 2];
    my ($zx, $zy, $zz) = ($ex - $cx, $ey - $cy, $ez - $cz);
    if (abs($zx) < 1e-6 && abs($zy) < 1e-6 && abs($zz) < 1e-6) {
        return mat4_identity($out);
    }
    my $n = 1.0 / sqrt($zx * $zx + $zy * $zy + $zz * $zz);
    $zx *= $n; $zy *= $n; $zz *= $n;
    my $xx = $uy * $zz - $uz * $zy;
    my $xy = $uz * $zx - $ux * $zz;
    my $xz = $ux * $zy - $uy * $zx;
    $n = sqrt($xx * $xx + $xy * $xy + $xz * $xz);
    $n = $n ? (1.0 / $n) : 0.0;
    $xx *= $n; $xy *= $n; $xz *= $n;
    my $yx = $zy * $xz - $zz * $xy;
    my $yy = $zz * $xx - $zx * $xz;
    my $yz = $zx * $xy - $zy * $xx;
    $n = sqrt($yx * $yx + $yy * $yy + $yz * $yz);
    $n = $n ? (1.0 / $n) : 0.0;
    $yx *= $n; $yy *= $n; $yz *= $n;
    @$out = (
        _f32($xx), _f32($yx), _f32($zx), _f32(0.0),
        _f32($xy), _f32($yy), _f32($zy), _f32(0.0),
        _f32($xz), _f32($yz), _f32($zz), _f32(0.0),
        _f32(-($xx * $ex + $xy * $ey + $xz * $ez)),
        _f32(-($yx * $ex + $yy * $ey + $yz * $ez)),
        _f32(-($zx * $ex + $zy * $ey + $zz * $ez)),
        _f32(1.0),
    );
    return $out;
}

sub view_up {
    my ($out, $eye, $center, $up) = @_;
    my $fx = _f32($center->[0]) - _f32($eye->[0]);
    my $fy = _f32($center->[1]) - _f32($eye->[1]);
    my $fz = _f32($center->[2]) - _f32($eye->[2]);
    my $ux = _f32($up->[0]);
    my $uy = _f32($up->[1]);
    my $uz = _f32($up->[2]);
    my $given = ($ux != 0.0 || $uy != 0.0 || $uz != 0.0) ? 1 : 0;
    $uy = 1.0 unless $given;
    my $cx = $fy * $uz - $fz * $uy;
    my $cy = $fz * $ux - $fx * $uz;
    my $cz = $fx * $uy - $fy * $ux;
    my $along_up = ($cx == 0.0 && $cy == 0.0 && $cz == 0.0 && ($fx != 0.0 || $fy != 0.0 || $fz != 0.0)) ? 1 : 0;
    if (!$along_up) {
        $out->[0] = $given ? _f32($up->[0]) : _f32(0.0);
        $out->[1] = $given ? _f32($up->[1]) : _f32(1.0);
        $out->[2] = $given ? _f32($up->[2]) : _f32(0.0);
        return $out;
    }
    my $along_z = ($ux == 0.0 && $uy == 0.0) ? 1 : 0;
    $out->[0] = _f32(0.0);
    $out->[1] = _f32($along_z ? 1.0 : 0.0);
    $out->[2] = _f32($along_z ? 0.0 : (($fx * $ux + $fy * $uy + $fz * $uz) < 0.0 ? -1.0 : 1.0));
    return $out;
}

sub look_at_matrix {
    my ($out, $eye, $center, $up) = @_;
    my @look_eye    = map { _f32($_) } @{$eye}[0 .. 2];
    my @look_center = map { _f32($_) } @{$center}[0 .. 2];
    my @look_up     = map { _f32($_) } @{$up}[0 .. 2];
    view_up(\@look_up, \@look_eye, \@look_center, \@look_up);
    return mat4_look_at($out, \@look_eye, \@look_center, \@look_up);
}

sub perspective_matrix {
    my ($out, $fov_deg, $aspect, $near, $far) = @_;
    return mat4_perspective($out, deg_to_rad($fov_deg), $aspect, $near, $far);
}

sub tile_frustum_matrix {
    my ($out, $fov_deg, $near, $far, $tile) = @_;
    my $top        = $near * POSIX::tan(deg_to_rad($fov_deg) * 0.5);
    my $right      = $top * ($tile->{fullWidth} / $tile->{fullHeight});
    my $left       = -$right + 2.0 * $right * ($tile->{x} / $tile->{fullWidth});
    my $tile_right = -$right + 2.0 * $right * (($tile->{x} + $tile->{width}) / $tile->{fullWidth});
    my $bottom     = -$top + 2.0 * $top * ($tile->{y} / $tile->{fullHeight});
    my $tile_top   = -$top + 2.0 * $top * (($tile->{y} + $tile->{height}) / $tile->{fullHeight});
    return mat4_frustum($out, $left, $tile_right, $bottom, $tile_top, $near, $far);
}

sub orthographic_matrix {
    my ($out, $height, $aspect, $near, $far) = @_;
    my $top   = $height / 2.0;
    my $right = $top * $aspect;
    @$out = (0.0) x 16;
    $out->[0]  = _f32(1.0 / $right);
    $out->[5]  = _f32(1.0 / $top);
    $out->[10] = _f32(-2.0 / ($far - $near));
    $out->[14] = _f32(-($far + $near) / ($far - $near));
    $out->[15] = _f32(1.0);
    return $out;
}

sub tile_orthographic_matrix {
    my ($out, $height, $near, $far, $tile) = @_;
    my $top        = $height / 2.0;
    my $right      = $top * ($tile->{fullWidth} / $tile->{fullHeight});
    my $left       = -$right + 2.0 * $right * ($tile->{x} / $tile->{fullWidth});
    my $tile_right = -$right + 2.0 * $right * (($tile->{x} + $tile->{width}) / $tile->{fullWidth});
    my $bottom     = -$top + 2.0 * $top * ($tile->{y} / $tile->{fullHeight});
    my $tile_top   = -$top + 2.0 * $top * (($tile->{y} + $tile->{height}) / $tile->{fullHeight});
    @$out = (0.0) x 16;
    $out->[0]  = _f32(2.0 / ($tile_right - $left));
    $out->[5]  = _f32(2.0 / ($tile_top - $bottom));
    $out->[10] = _f32(-2.0 / ($far - $near));
    $out->[12] = _f32(-($tile_right + $left) / ($tile_right - $left));
    $out->[13] = _f32(-($tile_top + $bottom) / ($tile_top - $bottom));
    $out->[14] = _f32(-($far + $near) / ($far - $near));
    $out->[15] = _f32(1.0);
    return $out;
}

1;
