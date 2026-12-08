package Math::Fractal::Noisemaker::Portable;

# Portable effect format admission and pass normalization.

use strict;
use warnings;
use JSON::PP ();
use Exporter 'import';

our @EXPORT_OK = qw(
    SUPPORTED_PORTABLE_FORMAT
    SUPPORTED_PORTABLE_VERSIONS
    assert_supported_portable_definition
    normalize_passes
);

use Scalar::Util qw(looks_like_number);
use constant SUPPORTED_PORTABLE_FORMAT => 'noisemaker-portable-effect';
our @SUPPORTED_PORTABLE_VERSIONS = (2);
my %TILING_MODES = map { $_ => 1 } qw(exact overlap none);
my %LOOP_LEVELS = map { $_ => 1 } qw(noise exact);
my %RADIUS_PX_KEYS = map { $_ => 1 } qw(px renderScale);
my %RADIUS_PARAM_KEYS = map { $_ => 1 } qw(param scale add min max abs renderScale);
my @RADIUS_COMBINE_KEYS = qw(max sum prod);

sub _is_finite_number {
    my ($v) = @_;
    return 0 if !defined $v || ref $v || JSON::PP::is_bool($v);
    return 0 unless looks_like_number($v);
    my $n = 0 + $v;
    return ($n == $n && $n != 9**9**9 && $n != -9**9**9) ? 1 : 0;
}

sub _is_bool_value {
    my ($v) = @_;
    return (defined $v && JSON::PP::is_bool($v)) ? 1 : 0;
}

sub _validate_sampling_radius {
    my ($spec, $globals, $base_path, $depth, $errors) = @_;
    if ($depth > 8) {
        push @$errors, "$base_path exceeds maximum nesting depth";
        return;
    }
    if (_is_finite_number($spec)) {
        push @$errors, "$base_path must be a non-negative finite number" if $spec < 0;
        return;
    }
    if (!defined $spec || ref $spec ne 'HASH') {
        push @$errors, "$base_path must be a non-negative number or a radius expression object";
        return;
    }
    my @keys = sort keys %$spec;
    if (!@keys) {
        push @$errors, "$base_path must not be empty";
        return;
    }
    my $has_px = exists $spec->{px} ? 1 : 0;
    my $has_param = exists $spec->{param} ? 1 : 0;
    my $combine_key;
    if (!$has_px && !$has_param) {
        for my $k (@RADIUS_COMBINE_KEYS) {
            if (exists $spec->{$k}) { $combine_key = $k; last; }
        }
    }
    my $form_count = $has_px + $has_param + (defined $combine_key ? 1 : 0);
    if ($form_count != 1) {
        push @$errors, "$base_path must specify exactly one of px, param, max, sum, or prod";
        return;
    }
    if ($has_px) {
        for my $k (@keys) {
            push @$errors, "$base_path.$k is not a recognized pixel-radius field" unless $RADIUS_PX_KEYS{$k};
        }
        push @$errors, "$base_path.px must be a non-negative finite number"
            unless _is_finite_number($spec->{px}) && $spec->{px} >= 0;
        if (exists $spec->{renderScale} && !_is_bool_value($spec->{renderScale})) {
            push @$errors, "$base_path.renderScale must be a boolean";
        }
        return;
    }
    if ($has_param) {
        for my $k (@keys) {
            push @$errors, "$base_path.$k is not a recognized parameter-radius field" unless $RADIUS_PARAM_KEYS{$k};
        }
        my $param = $spec->{param};
        if (!defined $param || ref $param || JSON::PP::is_bool($param) || $param eq '') {
            push @$errors, "$base_path.param must be a non-empty parameter name";
        } elsif (ref $globals eq 'HASH' && !exists $globals->{$param}) {
            push @$errors, "$base_path.param names '$param', which is not declared in globals";
        }
        for my $num_key (qw(scale add min max)) {
            if (exists $spec->{$num_key} && !_is_finite_number($spec->{$num_key})) {
                push @$errors, "$base_path.$num_key must be a finite number";
            }
        }
        my $mn = $spec->{min};
        my $mx = $spec->{max};
        push @$errors, "$base_path.min must be non-negative" if _is_finite_number($mn) && $mn < 0;
        push @$errors, "$base_path.max must be non-negative" if _is_finite_number($mx) && $mx < 0;
        push @$errors, "$base_path.min ($mn) must not exceed max ($mx)"
            if _is_finite_number($mn) && _is_finite_number($mx) && $mn > $mx;
        for my $bool_key (qw(abs renderScale)) {
            if (exists $spec->{$bool_key} && !_is_bool_value($spec->{$bool_key})) {
                push @$errors, "$base_path.$bool_key must be a boolean";
            }
        }
        return;
    }
    for my $k (@keys) {
        push @$errors, "$base_path.$k is not allowed alongside '$combine_key'" if $k ne $combine_key;
    }
    my $items = $spec->{$combine_key};
    if (ref $items ne 'ARRAY' || !@$items) {
        push @$errors, "$base_path.$combine_key must be a non-empty array of radius expressions";
        return;
    }
    for my $i (0 .. $#$items) {
        _validate_sampling_radius($items->[$i], $globals, "$base_path.$combine_key.$i", $depth + 1, $errors);
    }
}

sub _validate_tiling_and_loop {
    my ($definition, $effect_id) = @_;
    my @errors;
    my $has_tiling = defined $definition->{tiling};
    my $has_reason = defined $definition->{tilingReason};
    my $has_radius = defined $definition->{samplingRadius};
    my $tiling = $definition->{tiling};
    my $reason = $definition->{tilingReason};
    my $radius = $definition->{samplingRadius};
    if (!$has_tiling) {
        push @errors, 'tilingReason requires tiling: "none"' if $has_reason;
        push @errors, 'samplingRadius requires a tiling declaration' if $has_radius;
    } elsif (ref $tiling || JSON::PP::is_bool($tiling) || !$TILING_MODES{$tiling}) {
        push @errors, "invalid tiling '$tiling' (expected 'exact', 'overlap', or 'none')";
    } elsif ($tiling eq 'exact') {
        push @errors, 'tilingReason is only allowed when tiling is "none"' if $has_reason;
        if ($has_radius && !(_is_finite_number($radius) && $radius == 0)) {
            push @errors, 'samplingRadius must be 0 or omitted when tiling is "exact"';
        }
    } elsif ($tiling eq 'overlap') {
        push @errors, 'tilingReason is only allowed when tiling is "none"' if $has_reason;
        if (!$has_radius) {
            push @errors, 'samplingRadius is required when tiling is "overlap"';
        } else {
            my $globals = ref $definition->{globals} eq 'HASH' ? $definition->{globals} : $definition->{params};
            _validate_sampling_radius($radius, $globals, 'samplingRadius', 0, \@errors);
        }
    } elsif ($tiling eq 'none') {
        if (ref $reason || JSON::PP::is_bool($reason) || !defined $reason || $reason !~ /\S/) {
            push @errors, 'tilingReason must be a non-empty string when tiling is "none"';
        }
        push @errors, 'samplingRadius must be omitted when tiling is "none"' if $has_radius;
    }
    if (defined $definition->{loopLevel}) {
        my $ll = $definition->{loopLevel};
        if (ref $ll || JSON::PP::is_bool($ll) || !$LOOP_LEVELS{$ll}) {
            push @errors, "invalid loopLevel '$ll' (expected 'noise' or 'exact')";
        }
    }
    die "$effect_id: " . join('; ', @errors) . "\n" if @errors;
}

sub assert_supported_portable_definition {
    my ($definition, $effect_id) = @_;
    $effect_id = '<effect>' unless defined $effect_id;
    die "$effect_id: effect definition must be a hash reference\n"
        unless ref $definition eq 'HASH';

    _validate_tiling_and_loop($definition, $effect_id);
    return $definition unless exists $definition->{format};

    my $fmt = $definition->{format};
    my $version = $definition->{version};

    if (!defined $fmt || ref $fmt || $fmt ne SUPPORTED_PORTABLE_FORMAT) {
        my $shown = defined $fmt ? "'$fmt'" : 'undef';
        die "$effect_id: unsupported portable format $shown\n";
    }
    if (!defined $version || ref $version || JSON::PP::is_bool($version)
        || $version !~ /\A[0-9]+\z/
        || !grep { $_ == $version } @SUPPORTED_PORTABLE_VERSIONS) {
        my $shown = defined $version ? "'$version'" : 'undef';
        my $supported = join(', ', @SUPPORTED_PORTABLE_VERSIONS);
        die "$effect_id: unsupported portable format version $shown (supported: $supported)\n";
    }
    return $definition;
}

sub normalize_passes {
    my ($passes) = @_;
    return [@$passes] if ref $passes eq 'ARRAY';
    if (ref $passes eq 'HASH') {
        return [map {
            my $p = $passes->{$_};
            ref $p eq 'HASH' && !defined $p->{name} ? { %$p, name => $_ } : $p;
        } sort keys %$passes];
    }
    return [];
}

1;
