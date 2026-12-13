package Math::Fractal::Noisemaker::ViewContext;

# Shared camera view context matching noisemaker-for-cpu
# src/runtime/view-context.js.

use strict;
use warnings;
use Exporter 'import';
use POSIX ();
use Scalar::Util ();

use Math::Fractal::Noisemaker::Automation qw(resolve_automation_uniform);
use Math::Fractal::Noisemaker::CameraContract qw(
    %CAMERA_FIELDS
    to_webgpu_clip
    validate_program_camera
);
use Math::Fractal::Noisemaker::CameraMath qw(
    deg_to_rad
    look_at_matrix
    mat4_create
    mat4_invert
    mat4_multiply
    orthographic_matrix
    perspective_matrix
    tile_frustum_matrix
    tile_orthographic_matrix
);

our @EXPORT_OK = qw(
    resolve_tile
    normalize_view_bindings
    default_view_bindings
    evaluate_program_view_globals
);

my @BACKENDS    = qw(webgl2 webgpu);
my @PROJECTIONS = qw(perspective orthographic);
my $INF         = 9**9**9;

sub _f32 { unpack('f', pack('f', $_[0])) }

sub _is_finite {
    my ($v) = @_;
    return 0 unless defined $v && !ref $v && Scalar::Util::looks_like_number($v);
    my $n = $v + 0;
    return ($n == $n && abs($n) != $INF) ? 1 : 0;
}

sub resolve_tile {
    my ($region, $width, $height) = @_;
    return undef unless ref $region eq 'HASH';
    my $offset   = $region->{offset};
    my $full_res = $region->{fullResolution};
    return undef unless ref $offset eq 'ARRAY' && @$offset == 2;
    return undef unless ref $full_res eq 'ARRAY' && @$full_res == 2;
    my ($x, $y) = ($offset->[0], $offset->[1]);
    my ($fw, $fh) = ($full_res->[0], $full_res->[1]);
    return undef unless _is_finite($x) && _is_finite($y) && _is_finite($fw) && _is_finite($fh);
    ($x, $y, $fw, $fh) = map { $_ + 0.0 } ($x, $y, $fw, $fh);
    return undef if $fw <= 0 || $fh <= 0;
    return undef if $x == 0 && $y == 0 && $fw == $width && $fh == $height;
    return {
        x          => $x,
        y          => $y,
        width      => $width + 0.0,
        height     => $height + 0.0,
        fullWidth  => $fw,
        fullHeight => $fh,
    };
}

sub _matrix_set {
    return {
        projection            => mat4_create(),
        viewProjection        => mat4_create(),
        inverseViewProjection => mat4_create(),
    };
}

sub new {
    my ($class, $camera) = @_;
    $camera = Math::Fractal::Noisemaker::CameraContract->new() unless defined $camera;
    my %sets;
    for my $b (@BACKENDS) {
        $sets{$b} = { map { $_ => _matrix_set() } @PROJECTIONS };
    }
    return bless {
        camera        => $camera,
        width         => 1,
        height        => 1,
        aspect        => 1.0,
        tile_region   => undef,
        tile          => undef,
        render_scale  => 1.0,
        position      => [0.0, 0.0, 5.0],
        target        => [0.0, 0.0, 0.0],
        up            => [0.0, 1.0, 0.0],
        fov           => 60.0,
        ortho_height  => 2.0,
        near          => 0.1,
        far           => 1000.0,
        tan_half_fov  => POSIX::tan(deg_to_rad(60.0) * 0.5),
        view_matrix   => mat4_create(),
        _sets         => \%sets,
    }, $class;
}

sub latch {
    my ($self, $width, $height, $tile_region, $camera) = @_;
    $self->{camera} = $camera if defined $camera;
    my $state = $self->{camera}->state;
    $self->{width}        = $width;
    $self->{height}       = $height;
    $self->{tile_region}  = $tile_region;
    $self->{render_scale} = (ref $tile_region eq 'HASH' && defined $tile_region->{renderScale})
        ? $tile_region->{renderScale} : 1.0;
    my $tile = resolve_tile($tile_region, $width, $height);
    $self->{tile}         = $tile;
    $self->{aspect}       = $tile ? ($tile->{fullWidth} / $tile->{fullHeight}) : ($width / $height);
    $self->{position}     = [ @{ $state->{pos} } ];
    $self->{target}       = [ @{ $state->{target} } ];
    $self->{up}           = [ @{ $state->{up} } ];
    $self->{fov}          = $state->{fov} + 0.0;
    $self->{ortho_height} = $state->{height} + 0.0;
    $self->{near}         = $state->{near} + 0.0;
    $self->{far}          = $state->{far} + 0.0;
    $self->{tan_half_fov} = POSIX::tan(deg_to_rad($self->{fov}) * 0.5);

    look_at_matrix($self->{view_matrix}, $state->{pos}, $state->{target}, $state->{up});
    my $gl = $self->{_sets}{webgl2};
    if ($tile) {
        tile_frustum_matrix($gl->{perspective}{projection}, $self->{fov}, $self->{near}, $self->{far}, $tile);
        tile_orthographic_matrix($gl->{orthographic}{projection}, $self->{ortho_height}, $self->{near}, $self->{far}, $tile);
    }
    else {
        perspective_matrix($gl->{perspective}{projection}, $self->{fov}, $width / $height, $self->{near}, $self->{far});
        orthographic_matrix($gl->{orthographic}{projection}, $self->{ortho_height}, $width / $height, $self->{near}, $self->{far});
    }
    for my $projection (@PROJECTIONS) {
        @{ $self->{_sets}{webgpu}{$projection}{projection} } = @{ $gl->{$projection}{projection} };
        to_webgpu_clip($self->{_sets}{webgpu}{$projection}{projection});
        for my $backend (@BACKENDS) {
            my $mset = $self->{_sets}{$backend}{$projection};
            mat4_multiply($mset->{viewProjection}, $mset->{projection}, $self->{view_matrix});
            if (!defined mat4_invert($mset->{inverseViewProjection}, $mset->{viewProjection})) {
                @{ $mset->{inverseViewProjection} } = (0.0) x 16;
            }
        }
    }
    return $self;
}

sub matrices {
    my ($self, $backend, $projection) = @_;
    $backend    //= 'webgl2';
    $projection //= 'perspective';
    my $bset = $self->{_sets}{$backend};
    die "no view matrices for backend '$backend' and projection '$projection'\n"
        unless ref $bset eq 'HASH' && exists $bset->{$projection};
    return $bset->{$projection};
}

sub write_globals {
    my ($self, $globals_out, $backend) = @_;
    my $out  = ref $globals_out eq 'HASH' ? $globals_out : {};
    my $mset = $self->matrices($backend // 'webgl2', 'perspective');
    $out->{viewMatrix}            = [ map { _f32($_) } @{ $self->{view_matrix} } ];
    $out->{projectionMatrix}      = [ map { _f32($_) } @{ $mset->{projection} } ];
    $out->{inverseViewProjection} = [ map { _f32($_) } @{ $mset->{inverseViewProjection} } ];
    $out->{viewPosition}          = [ map { _f32($_) } @{ $self->{position} } ];
    $out->{viewNear}              = _f32($self->{near});
    $out->{viewFar}               = _f32($self->{far});
    $out->{viewTanHalfFov}        = _f32($self->{tan_half_fov});
    $out->{viewOrthoHeight}       = _f32($self->{ortho_height});
    return $out;
}

sub normalize_view_bindings {
    my ($raw) = @_;
    return {
        viewMatrix            => [ map { _f32($_) } @{ $raw->{viewMatrix} } ],
        projectionMatrix      => [ map { _f32($_) } @{ $raw->{projectionMatrix} } ],
        inverseViewProjection => [ map { _f32($_) } @{ $raw->{inverseViewProjection} } ],
        viewPosition          => [ map { _f32($_) } @{ $raw->{viewPosition} } ],
        viewNear              => _f32($raw->{viewNear}),
        viewFar               => _f32($raw->{viewFar}),
        viewTanHalfFov        => _f32($raw->{viewTanHalfFov}),
        viewOrthoHeight       => _f32($raw->{viewOrthoHeight}),
    };
}

sub default_view_bindings {
    my ($width, $height, $tile_offset, $full_resolution) = @_;
    my $ctx = __PACKAGE__->new();
    my $region = (defined $tile_offset && defined $full_resolution)
        ? {
            offset         => [ $tile_offset->[0] + 0.0, $tile_offset->[1] + 0.0 ],
            fullResolution => [ $full_resolution->[0] + 0.0, $full_resolution->[1] + 0.0 ],
        }
        : undef;
    $ctx->latch($width, $height, $region);
    return normalize_view_bindings($ctx->write_globals({}, 'webgl2'));
}

sub evaluate_program_view_globals {
    my ($program_camera, $width, $height, $time, $tile_region) = @_;
    if (!$program_camera) {
        return default_view_bindings(
            $width, $height,
            ref $tile_region eq 'HASH' ? $tile_region->{offset} : undef,
            ref $tile_region eq 'HASH' ? $tile_region->{fullResolution} : undef,
        );
    }
    my %fields = map {
        my $v = $program_camera->{fields}{$_};
        $_ => (ref $v eq 'ARRAY' ? [@$v] : $v);
    } keys %{ $program_camera->{fields} };
    for my $name (@{ $program_camera->{bound} || [] }) {
        my ($cmin, $cmax) = @{ $CAMERA_FIELDS{$name}{range} };
        $fields{$name} = resolve_automation_uniform(
            $program_camera->{fields}{$name}, $time, { min => $cmin, max => $cmax }
        );
    }
    my $validated = eval { validate_program_camera(\%fields) };
    if ($@) {
        (my $msg = $@) =~ s/\n+$//;
        die "The program camera at time $time is refused: $msg\n";
    }
    my $ctx = __PACKAGE__->new(Math::Fractal::Noisemaker::CameraContract->new($validated));
    $ctx->latch($width, $height, $tile_region);
    return normalize_view_bindings($ctx->write_globals({}, 'webgl2'));
}

1;
