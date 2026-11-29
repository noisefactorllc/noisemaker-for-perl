package Math::Fractal::Noisemaker::PassRunner;

# Per-pixel pass runner — turns a compiled kernel into filled Surface data.
#
# Faithful port of noisemaker-cpu src/runtime/pass-runner.js. GLSL uses a
# BOTTOM-LEFT origin with pixel centers at (x+0.5, y+0.5); surface storage is
# top-down. So for top-down row y we feed the kernel fy = height-y-0.5
# (bottom-left) and uv = fragCoord / resolution. The kernel writes 4 floats
# into $out; we store them into the top-down row.

use strict;
use B ();
use warnings;
use Exporter 'import';
use List::Util qw(min max);

use Math::Fractal::Noisemaker::Surface;
use Math::Fractal::Noisemaker::Runtime;

our @EXPORT_OK = qw(run_pass run_pass_deriv run_pass_mrt blend_pass_output);

sub _f32 { unpack('f', pack('f', $_[0])) }

package Math::Fractal::Noisemaker::Ctx;

# Per-render context handed to each kernel invocation. rt/uniforms/textures/
# resolution/time/seed are set once per pass; frag_coord/uv per pixel.

sub new {
    my ($class, %args) = @_;
    my $self = bless {
        rt         => $args{rt},
        uniforms   => defined $args{uniforms} ? $args{uniforms} : {},
        textures   => defined $args{textures} ? $args{textures} : {},
        resolution => $args{resolution},
        time       => Math::Fractal::Noisemaker::PassRunner::_f32(defined $args{time} ? $args{time} : 0.0),
        seed       => defined $args{seed} ? $args{seed} : 1,
        blank      => $args{blank},    # 1x1 blank surface for unbound samplers
        frag_coord => undef,
        uv         => undef,
    }, $class;
    return $self;
}

sub rt         { $_[0]{rt} }
sub uniforms   { $_[0]{uniforms} }
sub textures   { $_[0]{textures} }
sub resolution { $_[0]{resolution} }
sub time       { $_[0]{time} }
sub seed       { $_[0]{seed} }
sub frag_coord { $_[0]{frag_coord} }
sub uv         { $_[0]{uv} }

# Sampler lookup with the WebGL unbound-sampler default: a missing binding
# reads as a 1x1 black surface (the Python port's _DefaultTex).
sub texture_binding {
    my ($self, $name) = @_;
    my $t = $self->{textures}{$name};
    return defined $t ? $t : $self->{blank};
}

package Math::Fractal::Noisemaker::PassRunner;

sub _blend_factor {
    my ($factor) = @_;
    my $key = lc($factor // 'one');
    # GL enum numbers and named strings are distinct descriptor values.
    return sub { 1 } if $key =~ /\A\d+\z/
        && !(B::svref_2object(\$factor)->FLAGS & (B::SVf_IOK | B::SVf_NOK));
    $key =~ tr/_/-/;
    return sub { 0 } if $key eq '0' || $key eq 'zero';
    return sub { $_[0] } if $key =~ /\A(?:768|src-color|src)\z/;
    return sub { 1 - $_[0] } if $key =~ /\A(?:769|one-minus-src-color|one-minus-src)\z/;
    return sub { $_[2] } if $key eq '770' || $key eq 'src-alpha';
    return sub { 1 - $_[2] } if $key eq '771' || $key eq 'one-minus-src-alpha';
    return sub { $_[3] } if $key eq '772' || $key eq 'dst-alpha';
    return sub { 1 - $_[3] } if $key eq '773' || $key eq 'one-minus-dst-alpha';
    return sub { $_[1] } if $key =~ /\A(?:774|dst-color|dst)\z/;
    return sub { 1 - $_[1] } if $key =~ /\A(?:775|one-minus-dst-color|one-minus-dst)\z/;
    return sub { 1 };
}

sub blend_pass_output {
    my ($blend, $surface, $previous) = @_;
    my ($source_weight, $dest_weight) = map { _blend_factor($_) }
        ref $blend eq 'ARRAY' ? @{$blend}[0, 1] : ('one', 'one');
    my $out = $surface->data;
    my $back = $previous && $previous->width == $surface->width && $previous->height == $surface->height
        ? $previous->data : undef;
    for (my $pixel = 0; $pixel < @$out; $pixel += 4) {
        my $src_alpha = $out->[$pixel + 3];
        my $dst_alpha = $back ? $back->[$pixel + 3] : 0;
        for my $i ($pixel .. $pixel + 3) {
            my $src = $out->[$i];
            my $dst = $back ? $back->[$i] : 0;
            $out->[$i] = _f32($src * $source_weight->($src, $dst, $src_alpha, $dst_alpha)
                + $dst * $dest_weight->($src, $dst, $src_alpha, $dst_alpha));
        }
    }
}

# An authored pass viewport scopes the pixel loop to the viewport's box on the
# destination (cpu's runPass/runCanonicalMrtPass viewport handling): authored
# y=0 addresses the bottom row of the presented image, so the top-down row
# range is [height - y - h, height - y) and the column range is [x, x + w),
# clamped to the attachment. Passes without a viewport cover every pixel.
sub _viewport_range {
    my ($viewport, $width, $height) = @_;
    return (0, $height, 0, $width) unless $viewport;
    return (
        max(0, $height - $viewport->{y} - $viewport->{h}),
        min($height, $height - $viewport->{y}),
        max(0, $viewport->{x}),
        min($width, $viewport->{x} + $viewport->{w}),
    );
}

sub run_pass {
    my ($kernel, $ctx, $width, $height, $viewport, $destination) = @_;
    my $surf = defined $destination ? $destination : Math::Fractal::Noisemaker::Surface->new($width, $height);
    my $data = $surf->data;
    my $out  = [0.0, 0.0, 0.0, 0.0];
    my $fw   = 0.0 + $width;
    my $fh   = 0.0 + $height;
    $ctx->{resolution} = [$fw, $fh] unless defined $ctx->{resolution};
    my ($row_start, $row_end, $col_start, $col_end) = _viewport_range($viewport, $width, $height);
    for (my $y = $row_start; $y < $row_end; $y++) {
        my $fy   = $height - $y - 0.5;
        my $base = $y * $width * 4;
        for (my $x = $col_start; $x < $col_end; $x++) {
            my $fx = $x + 0.5;
            $ctx->{frag_coord} = [$fx, $fy, 0.0, 1.0];
            $ctx->{uv}         = [_f32($fx / $fw), _f32($fy / $fh)];
            $kernel->($ctx, $out);
            my $i = $base + $x * 4;
            @{$data}[$i .. $i + 3] = @$out;
        }
    }
    return $surf;
}

# Multiple-render-target pass runner. The kernel writes four consecutive
# components per output into one scratch array; every destination shares the
# same pixel loop and therefore must have identical dimensions.
sub run_pass_mrt {
    my ($kernel, $ctx, $destinations, $viewport) = @_;
    die "MRT pass requires at least one destination\n" unless @$destinations;
    my ($width, $height) = ($destinations->[0]->width, $destinations->[0]->height);
    for my $surface (@$destinations) {
        die "MRT destinations must share dimensions\n"
            if $surface->width != $width || $surface->height != $height;
    }
    my $out = [(0.0) x (4 * @$destinations)];
    my $fw = 0.0 + $width;
    my $fh = 0.0 + $height;
    $ctx->{resolution} = [$fw, $fh];
    my ($row_start, $row_end, $col_start, $col_end) = _viewport_range($viewport, $width, $height);
    for (my $y = $row_start; $y < $row_end; $y++) {
        my $fy = $height - $y - 0.5;
        for (my $x = $col_start; $x < $col_end; $x++) {
            my $fx = $x + 0.5;
            $ctx->{frag_coord} = [$fx, $fy, 0.0, 1.0];
            $ctx->{uv} = [_f32($fx / $fw), _f32($fy / $fh)];
            $kernel->($ctx, $out);
            my $offset = ($y * $width + $x) * 4;
            for my $index (0 .. $#$destinations) {
                @{ $destinations->[$index]->data }[$offset .. $offset + 3]
                    = @$out[$index * 4 .. $index * 4 + 3];
            }
        }
    }
    return $destinations;
}

# Pass runner for kernels using dFdx/dFdy/fwidth. Mirrors the reference
# engine's wrapDerivatives: derivatives are computed in bottom-left pixel
# space over 2x2 quads. Each quad's 4 corners are probed in 'record' mode
# (arguments captured, no edge clamping — probes may fall outside the image
# like the GPU); each real pixel then replays with FINE derivatives selected
# by its parity.
sub run_pass_deriv {
    my ($kernel, $ctx, $width, $height, $viewport, $destination) = @_;
    my $surf = defined $destination ? $destination : Math::Fractal::Noisemaker::Surface->new($width, $height);
    my $data = $surf->data;
    my $rt   = $ctx->{rt};
    my $fw   = 0.0 + $width;
    my $fh   = 0.0 + $height;
    $ctx->{resolution} = [$fw, $fh] unless defined $ctx->{resolution};

    my $set_frag = sub {
        my ($fx, $fy) = @_;
        $ctx->{frag_coord} = [$fx, $fy, 0.0, 1.0];
        $ctx->{uv}         = [_f32($fx / $fw), _f32($fy / $fh)];
    };
    my $probe = sub {
        my ($fx, $fy) = @_;
        $set_frag->($fx, $fy);
        $rt->deriv_reset('record');
        $kernel->($ctx, [0.0, 0.0, 0.0, 0.0]);
        return $rt->deriv_log;
    };

    my (%lane_cache, %diff_cache);
    my ($row_start, $row_end, $col_start, $col_end) = _viewport_range($viewport, $width, $height);
    for (my $y = $row_start; $y < $row_end; $y++) {
        my $fy = $height - $y - 0.5;
        for (my $x = $col_start; $x < $col_end; $x++) {
            my $fx      = $x + 0.5;
            my $pixel_x = $x;
            my $pixel_y = $height - 1 - $y;    # bottom-left pixel row
            my ($quad_x, $quad_y) = ($pixel_x >> 1, $pixel_y >> 1);
            my $qkey  = "$quad_x,$quad_y";
            my $lanes = $lane_cache{$qkey};
            if (!$lanes) {
                my ($x0, $y0) = ($quad_x * 2 + 0.5, $quad_y * 2 + 0.5);
                $lanes = [
                    $probe->($x0,     $y0),
                    $probe->($x0 + 1, $y0),
                    $probe->($x0,     $y0 + 1),
                    $probe->($x0 + 1, $y0 + 1),
                ];
                $lane_cache{$qkey} = $lanes;
            }
            my ($xp, $yp) = ($pixel_x & 1, $pixel_y & 1);
            my $dkey  = "$qkey,$xp,$yp";
            my $diffs = $diff_cache{$dkey};
            if (!$diffs) {
                $diffs = $rt->deriv_fine($lanes, $xp, $yp);
                $diff_cache{$dkey} = $diffs;
            }
            $set_frag->($fx, $fy);
            $rt->deriv_reset('replay', $diffs);
            my $out = [0.0, 0.0, 0.0, 0.0];
            $kernel->($ctx, $out);
            my $i = ($y * $width + $x) * 4;
            @{$data}[$i .. $i + 3] = @$out;
        }
    }
    $rt->deriv_reset(undef);
    return $surf;
}

1;
