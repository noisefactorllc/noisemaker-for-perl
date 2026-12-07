package Math::Fractal::Noisemaker::Legacy1x;

# Immutable, edition-specific 1.x shader supply for `shaders 1`, `shaders 1.0`,
# and `shaders 1.0.353` pragmas.
#
# Loads content-addressed effect definitions and transpiled Perl kernels from
# `lib/Math/Fractal/Noisemaker/legacy_1x/` (built directly from pinned upstream
# 1.x releases), with zero dependency on the rolling 2.x bundle.

use strict;
use warnings;
use File::Basename ();
use File::Spec ();
use JSON::PP ();
use Storable qw(dclone);

use Math::Fractal::Noisemaker::KernelCache;

my $_JSON = JSON::PP->new->utf8;
my %_ARCHIVES;
my %_BUNDLED_EDITIONS;
our $CURRENT_EDITION;

sub parse_pragma {
    my ($version) = @_;
    if (!defined $version || ref $version || $version !~ /\A1(?:\.(?:0|[1-9][0-9]*)){0,2}\z/) {
        my $shown = defined $version ? "'$version'" : 'undef';
        die "Invalid shaders pragma version $shown: expected 1, 1.0, or 1.0.353\n";
    }
    my @parts = split /\./, $version;
    my $precision = @parts == 1 ? 'major' : @parts == 2 ? 'minor' : 'patch';
    return {
        version      => $version,
        precision    => $precision,
        path_segment => "/$version/",
    };
}

sub archive_dir {
    return $ENV{NOISEMAKER_LEGACY_1X_DIR}
        || File::Spec->catdir(File::Basename::dirname(__FILE__), 'legacy_1x');
}

sub _load_archive {
    my ($dir) = @_;
    $dir = archive_dir() unless defined $dir;
    return $_ARCHIVES{$dir} if exists $_ARCHIVES{$dir};

    my $ed_path = File::Spec->catfile($dir, 'editions.json');
    my $cat_path = File::Spec->catfile($dir, 'catalog.json');
    open my $efh, '<:raw', $ed_path or die "cannot read legacy 1.x editions $ed_path: $!\n";
    local $/;
    my $ed_doc = $_JSON->decode(scalar <$efh>);
    close $efh;

    open my $cfh, '<:raw', $cat_path or die "cannot read legacy 1.x catalog $cat_path: $!\n";
    my $cat_doc = $_JSON->decode(scalar <$cfh>);
    close $cfh;

    $_ARCHIVES{$dir} = {
        line_map    => $ed_doc->{lineMap},
        editions    => $ed_doc->{editions},
        catalog     => $cat_doc,
        kernels_dir => File::Spec->catdir($dir, 'kernels'),
    };
    return $_ARCHIVES{$dir};
}

sub bundled_releases {
    my ($dir) = @_;
    return _load_archive($dir)->{line_map};
}

sub load_bundled_edition {
    my ($resolved_version, %opt) = @_;
    my $dir = defined $opt{dir} ? $opt{dir} : archive_dir();
    my $cache_key = "$dir\0$resolved_version";
    return $_BUNDLED_EDITIONS{$cache_key} if exists $_BUNDLED_EDITIONS{$cache_key};

    my $archive = _load_archive($dir);
    my $spec = $archive->{editions}{$resolved_version};
    return undef unless ref $spec eq 'HASH';

    my $catalog = $archive->{catalog};
    my %effects;
    for my $eid (keys %{ $spec->{effects} || {} }) {
        my $digest = $spec->{effects}{$eid};
        my $rec = $catalog->{$digest};
        die "missing legacy 1.x catalog entry $digest for $resolved_version $eid\n"
            unless ref $rec eq 'HASH';
        $effects{$eid} = dclone($rec);
    }

    my $kernels_dir = $archive->{kernels_dir};
    my %kernel_files;
    for my $key (keys %{ $spec->{kernels} || {} }) {
        my $digest = $spec->{kernels}{$key};
        $kernel_files{$key} = File::Spec->catfile($kernels_dir, "$digest.pl");
    }

    my $meta = {
        provenance => {
            version              => $spec->{version},
            revision             => $spec->{revision},
            sourceManifestDigest => $spec->{sourceManifestDigest},
        },
        effects => \%effects,
    };

    $_BUNDLED_EDITIONS{$cache_key} = {
        resolved_version       => $spec->{version},
        revision               => $spec->{revision},
        source_manifest_digest => $spec->{sourceManifestDigest},
        meta                   => $meta,
        effects                => \%effects,
        kernel_files           => \%kernel_files,
        kernel_cache           => Math::Fractal::Noisemaker::KernelCache->new,
    };
    return $_BUNDLED_EDITIONS{$cache_key};
}

sub default_provider {
    return sub {
        my ($version, $_parsed) = @_;
        my $line_map = bundled_releases();
        my $resolved = $line_map->{$version};
        return undef unless defined $resolved;
        return load_bundled_edition($resolved);
    };
}

sub resolve {
    my ($version, %opt) = @_;
    my $parsed = parse_pragma($version);
    my $has_provider = exists $opt{provider};
    my $provider = $has_provider ? $opt{provider} : default_provider();
    return undef unless defined $provider && $provider;

    my $supplied;
    if (ref $provider eq 'CODE') {
        $supplied = $provider->($version, $parsed);
    }
    elsif (ref $provider eq 'HASH') {
        $supplied = exists $provider->{$version} ? $provider->{$version} : $provider->{'*'};
    }
    return undef unless ref $supplied eq 'HASH' && ref $supplied->{effects} eq 'HASH';

    my $resolved_version = (defined $supplied->{resolved_version} && !ref $supplied->{resolved_version}
        && $supplied->{resolved_version} ne '') ? $supplied->{resolved_version} : $version;
    my $meta = ref $supplied->{meta} eq 'HASH' ? $supplied->{meta} : { effects => $supplied->{effects} };

    return {
        requested_version      => $version,
        resolved_version       => $resolved_version,
        revision               => $supplied->{revision},
        source_manifest_digest => $supplied->{source_manifest_digest},
        precision              => $parsed->{precision},
        meta                   => $meta,
        effects                => $supplied->{effects},
        kernel_files           => $supplied->{kernel_files},
        kernels                => $supplied->{kernels},
        kernel_cache           => $supplied->{kernel_cache} || Math::Fractal::Noisemaker::KernelCache->new,
    };
}

sub current_edition {
    return $CURRENT_EDITION;
}

sub with_edition {
    my ($edition, $code) = @_;
    local $CURRENT_EDITION = $edition;
    return $code->();
}

1;
