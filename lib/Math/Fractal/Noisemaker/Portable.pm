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

use constant SUPPORTED_PORTABLE_FORMAT => 'noisemaker-portable-effect';
our @SUPPORTED_PORTABLE_VERSIONS = (2);

sub assert_supported_portable_definition {
    my ($definition, $effect_id) = @_;
    $effect_id = '<effect>' unless defined $effect_id;
    die "$effect_id: effect definition must be a hash reference\n"
        unless ref $definition eq 'HASH';

    my $fmt = $definition->{format};
    my $version = $definition->{version};
    return $definition if !defined $fmt && !defined $version;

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
