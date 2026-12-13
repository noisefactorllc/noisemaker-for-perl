package Math::Fractal::Noisemaker::CameraContract;

# Shared program camera contract matching noisemaker-for-cpu
# src/runtime/camera-contract.js.

use strict;
use warnings;
use Exporter 'import';
use Scalar::Util ();

use Math::Fractal::Noisemaker::CameraMath qw(
    look_at_matrix
    orthographic_matrix
    perspective_matrix
);

our @EXPORT_OK = qw(
    %CAMERA_FIELDS
    @CAMERA_FIELD_ORDER
    default_program_camera
    validate_program_camera
    to_webgpu_clip
    view_matrix
    projection_matrix
);

our @CAMERA_FIELD_ORDER = qw(pos target up fov height near far);
our %CAMERA_FIELDS = (
    pos    => { type => 'vec3',  default => [0.0, 0.0, 5.0], range => [-100.0, 100.0] },
    target => { type => 'vec3',  default => [0.0, 0.0, 0.0], range => [-100.0, 100.0] },
    up     => { type => 'vec3',  default => [0.0, 1.0, 0.0], range => [-1.0, 1.0] },
    fov    => { type => 'float', default => 60.0,            range => [1.0, 179.0] },
    height => { type => 'float', default => 2.0,             range => [0.01, 100.0] },
    near   => { type => 'float', default => 0.1,             range => [0.0001, 10000.0] },
    far    => { type => 'float', default => 1000.0,          range => [0.0001, 10000.0] },
);

my $INF = 9**9**9;

sub _f32 { unpack('f', pack('f', $_[0])) }

sub _is_finite_number {
    my ($v) = @_;
    return 0 unless defined $v && !ref $v && Scalar::Util::looks_like_number($v);
    my $n = $v + 0;
    return ($n == $n && abs($n) != $INF) ? 1 : 0;
}

sub default_program_camera {
    my %cam;
    for my $name (@CAMERA_FIELD_ORDER) {
        my $spec = $CAMERA_FIELDS{$name};
        $cam{$name} = $spec->{type} eq 'vec3' ? [ @{ $spec->{default} } ] : $spec->{default};
    }
    return \%cam;
}

sub validate_program_camera {
    my ($camera) = @_;
    die "camera must be a hashref\n" unless ref $camera eq 'HASH';
    for my $name (sort keys %$camera) {
        die "camera has no field '$name'\n" unless exists $CAMERA_FIELDS{$name};
    }
    for my $name (@CAMERA_FIELD_ORDER) {
        my $spec  = $CAMERA_FIELDS{$name};
        my $value = $camera->{$name};
        if ($spec->{type} eq 'vec3') {
            if (ref $value ne 'ARRAY' || @$value != 3
                || grep { !_is_finite_number($_) } @$value) {
                die "camera.$name must be three finite numbers\n";
            }
        }
        elsif (!_is_finite_number($value)) {
            die "camera.$name must be a finite number\n";
        }
    }
    if (_f32($camera->{pos}[0]) == _f32($camera->{target}[0])
        && _f32($camera->{pos}[1]) == _f32($camera->{target}[1])
        && _f32($camera->{pos}[2]) == _f32($camera->{target}[2])) {
        die "camera.pos must not equal camera.target\n";
    }
    if (!($camera->{fov} > 0 && $camera->{fov} <= 179)) {
        die "camera.fov must be greater than 0 and at most 179 degrees (got $camera->{fov})\n";
    }
    if (!($camera->{height} > 0)) {
        die "camera.height must be greater than 0 (got $camera->{height})\n";
    }
    if (!($camera->{near} > 0)) {
        die "camera.near must be greater than 0 (got $camera->{near})\n";
    }
    if (!($camera->{far} > $camera->{near})) {
        die "camera.far must be greater than camera.near (got $camera->{far})\n";
    }
    return $camera;
}

sub new {
    my ($class, $fields) = @_;
    my $self = bless {
        _state   => default_program_camera(),
        _written => {},
    }, $class;
    $self->set($fields) if defined $fields;
    return $self;
}

sub set {
    my ($self, $fields) = @_;
    die "camera fields must be a hashref\n" unless ref $fields eq 'HASH';
    my %nxt = map {
        my $v = $self->{_state}{$_};
        $_ => (ref $v eq 'ARRAY' ? [@$v] : $v);
    } keys %{ $self->{_state} };
    for my $name (keys %$fields) {
        die "camera has no field '$name'\n" unless exists $CAMERA_FIELDS{$name};
        my $val = $fields->{$name};
        $nxt{$name} = ($CAMERA_FIELDS{$name}{type} eq 'vec3' && ref $val eq 'ARRAY') ? [@$val] : $val;
    }
    $self->{_state} = validate_program_camera(\%nxt);
    $self->{_written}{$_} = 1 for keys %$fields;
    return $self;
}

sub state { $_[0]{_state} }

sub to_webgpu_clip {
    my ($m) = @_;
    for my $col (0 .. 3) {
        my $i = $col * 4;
        $m->[ $i + 1 ] = _f32(-($m->[ $i + 1 ] + 0.0));
        $m->[ $i + 2 ] = _f32((($m->[ $i + 2 ] + 0.0) + ($m->[ $i + 3 ] + 0.0)) * 0.5);
    }
    return $m;
}

sub view_matrix {
    my ($out, $camera) = @_;
    return look_at_matrix($out, $camera->{pos}, $camera->{target}, $camera->{up});
}

sub projection_matrix {
    my ($out, $camera, $output, %opt) = @_;
    my $projection = $opt{projection} // 'perspective';
    my $backend    = $opt{backend}    // 'webgl2';
    my $width  = ref $output eq 'HASH' ? ($output->{width}  // 0) : 0;
    my $height = ref $output eq 'HASH' ? ($output->{height} // 0) : 0;
    die "the output must have a positive width and height\n" unless $width > 0 && $height > 0;
    my $aspect = $width / $height;
    if ($projection eq 'perspective') {
        perspective_matrix($out, $camera->{fov}, $aspect, $camera->{near}, $camera->{far});
    }
    elsif ($projection eq 'orthographic') {
        orthographic_matrix($out, $camera->{height}, $aspect, $camera->{near}, $camera->{far});
    }
    else {
        die "unknown projection '$projection'\n";
    }
    if ($backend eq 'webgpu') {
        to_webgpu_clip($out);
    }
    elsif ($backend ne 'webgl2') {
        die "unknown backend '$backend'\n";
    }
    return $out;
}

1;
