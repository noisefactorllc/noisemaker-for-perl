#!/usr/bin/env perl
# Build (or verify with `--check`) the immutable, edition-specific 1.x bundles
# under `lib/Math/Fractal/Noisemaker/legacy_1x/` directly from pinned upstream
# 1.x git commits.
#
# Each bundled 1.x release (`1.5.48`, `1.0.359`, `1.0.353`) records its exact
# upstream git commit, its `shaders/effects` source-manifest SHA-256, and its
# own content-addressed effect definitions and transpiled Perl kernels.
# Nothing under `lib/Math/Fractal/Noisemaker/legacy_1x/` reads rolling `bundle/`.

use strict;
use warnings;
use Cwd qw(abs_path);
use Digest::SHA ();
use Encode ();
use File::Basename qw(dirname basename);
use File::Find ();
use File::Path qw(make_path remove_tree);
use File::Spec ();
use File::Temp qw(tempdir);
use JSON::PP ();

use FindBin;
use lib "$FindBin::Bin/../lib";

use Math::Fractal::Noisemaker::KernelCache ();
use Math::Fractal::Noisemaker::Portable qw(assert_supported_portable_definition normalize_passes);
use Math::Fractal::Noisemaker::Transpiler::Build ();
use Math::Fractal::Noisemaker::Transpiler::CDN ();
use Math::Fractal::Noisemaker::Transpiler::Codegen qw(emit_perl);
use Math::Fractal::Noisemaker::Transpiler::Parser qw(parse);
use Math::Fractal::Noisemaker::Transpiler::Preprocess qw(normalize);

my $PROJECT_ROOT = abs_path(File::Spec->catdir($FindBin::Bin, '..'));
my $OUTPUT_DIR   = File::Spec->catdir($PROJECT_ROOT, 'lib', 'Math', 'Fractal', 'Noisemaker', 'legacy_1x');

my @SOURCES = (
    { version => '1.5.48',  revision => '8fe30fe6729f520fbb06951d0df7c2b86c2583c2' },
    { version => '1.0.359', revision => 'bd38cd7f91caab0914711022da72b24526640a16' },
    { version => '1.0.353', revision => '7c1ec2270057f89981b336aebad505fad351bc63' },
);

my %LINE_MAP = (
    '1'       => '1.5.48',
    '1.5'     => '1.5.48',
    '1.5.48'  => '1.5.48',
    '1.0'     => '1.0.359',
    '1.0.359' => '1.0.359',
    '1.0.353' => '1.0.353',
);

my @NAMESPACES = qw(classicNoisedeck filter filter3d mixer points render synth synth3d);
my %RENDER_ALLOWLIST = map { $_ => 1 } qw(
    loopBegin loopEnd meshLoader meshRender pointsEmit pointsRender pointsBillboardRender
    render3d renderCubemap3d renderCubemapSurface renderLit3d renderLandscape3d
);
my %ITERATED_IDS = map { $_ => 1 } qw(
    filter/convolutionFeedback filter/feedback filter/motionBlur filter/temporalAberration
    filter3d/flow3d
    points/attractor points/buddhabrot points/dla points/flock points/flow points/hydraulic
    points/lenia points/life points/physarum points/physical
    render/loopBegin render/pointsBillboardRender render/pointsEmit render/pointsRender
    synth/cellularAutomata synth/mnca synth/navierStokes synth/reactionDiffusion
    synth3d/cellularAutomata3d synth3d/reactionDiffusion3d
);

my $JSON_CANON = JSON::PP->new->utf8->canonical(1);
my $JSON_PRETTY = JSON::PP->new->utf8->canonical(1)->pretty(1);

my $NODE_DUMP_SCRIPT = <<'JS';
import { existsSync, readdirSync, readFileSync } from 'node:fs'
import { extname, join } from 'node:path'
import { pathToFileURL } from 'node:url'

const treeDir = process.argv[1]
const namespaces = JSON.parse(process.argv[2])
const renderAllow = new Set(JSON.parse(process.argv[3]))
const effectsRoot = join(treeDir, 'shaders', 'effects')
const { stdEnums } = await import(pathToFileURL(join(treeDir, 'shaders', 'src', 'lang', 'std_enums.js')).href)

function resolveGlobals(globals) {
  const out = {}
  for (const [k, raw] of Object.entries(globals || {})) {
    if (!raw || typeof raw !== 'object') continue
    const spec = structuredClone(raw)
    if (spec.type === 'member' && !spec.choices && spec.enum && stdEnums?.[spec.enum]) {
      spec.choices = structuredClone(stdEnums[spec.enum])
    }
    out[k] = spec
  }
  return out
}

const effects = {}
for (const ns of namespaces) {
  const nsDir = join(effectsRoot, ns)
  if (!existsSync(nsDir)) continue
  for (const dirName of readdirSync(nsDir).sort()) {
    if (ns === 'render' && !renderAllow.has(dirName)) continue
    const id = `${ns}/${dirName}`
    const defPath = join(effectsRoot, id, 'definition.js')
    if (!existsSync(defPath)) continue
    let def = (await import(pathToFileURL(defPath).href)).default
    if (typeof def === 'function') def = new def()
    const params = resolveGlobals(def.globals)
    const paramOrder = Object.keys(params)
    const glslDir = join(effectsRoot, id, 'glsl')
    const programs = {}
    if (existsSync(glslDir)) {
      for (const f of readdirSync(glslDir).sort()) {
        const ext = extname(f)
        if (ext !== '.glsl' && ext !== '.frag') continue
        programs[f.slice(0, -ext.length)] = readFileSync(join(glslDir, f), 'utf8')
      }
    }
    const entry = {
      id,
      namespace: def.namespace || ns,
      func: def.func || dirName,
      params,
      paramOrder,
      passes: def.passes || [],
      textures: def.textures || {},
      programs,
    }
    for (const field of [
      'externalTexture', 'outputTex', 'outputTex3d', 'outputGeo',
      'outputXyz', 'outputVel', 'outputRgba', 'cooperatingGroups',
      'starter', 'tiling', 'samplingRadius', 'loopLevel', 'paramAliases',
      'format', 'version',
    ]) {
      if (def[field] !== undefined && def[field] !== null) entry[field] = def[field]
    }
    effects[id] = entry
  }
}
process.stdout.write(JSON.stringify(effects))
JS

sub _run_capture {
    my (@cmd) = @_;
    open my $fh, '-|', @cmd or die "cannot run @cmd: $!\n";
    binmode $fh;
    local $/;
    my $out = <$fh>;
    close $fh;
    die "command failed ($?): @cmd\n" if $? != 0;
    return $out;
}

sub _compute_effects_tree_digest {
    my ($tree_root) = @_;
    my $effects_dir = File::Spec->catdir($tree_root, 'shaders', 'effects');
    my @files;
    File::Find::find(
        sub { push @files, $File::Find::name if -f $_ },
        $effects_dir
    );
    @files = sort @files;
    my $sha = Digest::SHA->new(256);
    my $prefix = "$tree_root/";
    for my $full (@files) {
        (my $rel = $full) =~ s/^\Q$prefix\E//;
        open my $fh, '<:raw', $full or die "cannot read $full: $!\n";
        local $/;
        my $bytes = <$fh>;
        close $fh;
        $sha->add($rel, "\0", length($bytes), "\0", Digest::SHA::sha256_hex($bytes), "\n");
    }
    return $sha->hexdigest;
}

sub _extract_revision {
    my ($ref_repo, $revision, $dest_dir) = @_;
    make_path($dest_dir);
    my $tar_path = File::Spec->catfile($dest_dir, '.archive.tar');
    system('git', '-C', $ref_repo, 'archive', '--format=tar', '-o', $tar_path,
        $revision, '--', 'shaders/effects', 'shaders/src', 'share/palettes.json') == 0
        or die "git archive $revision failed\n";
    system('tar', '-xf', $tar_path, '-C', $dest_dir) == 0
        or die "tar extract $revision failed\n";
    unlink $tar_path;
    open my $pfh, '>:raw', File::Spec->catfile($dest_dir, 'package.json') or die $!;
    print $pfh "{\"type\":\"module\"}\n";
    close $pfh;
}

sub _infer_domain {
    my ($eid) = @_;
    my ($ns) = split m{/}, $eid, 2;
    return 'loop-begin' if $eid eq 'render/loopBegin';
    return 'loop-end' if $eid eq 'render/loopEnd';
    return 'volume-generator' if $ns eq 'synth3d';
    return 'volume-filter' if $ns eq 'filter3d';
    return 'volume-renderer' if index($eid, 'render/render') == 0;
    return 'image';
}

sub _pass_outputs {
    my ($p) = @_;
    my %out;
    my $outputs = $p->{outputs} || {};
    my $db = $p->{drawBuffers} || 0;
    for my $name (keys %$outputs) {
        my $mapped = ($db >= 2 && $name eq 'color') ? 'fragColor' : $name;
        $out{$mapped} = $outputs->{$name};
    }
    return \%out;
}

sub _add_iteration_metadata {
    my ($eid, $eff) = @_;
    return unless $ITERATED_IDS{$eid};
    $eff->{iterated} = JSON::PP::true;
    $eff->{params}{iterationCount} ||= {
        type    => 'int',
        default => 60,
        min     => 0,
        max     => 10000,
        cpuOnly => JSON::PP::true,
    };
    push @{ $eff->{paramOrder} }, 'iterationCount'
        unless grep { $_ eq 'iterationCount' } @{ $eff->{paramOrder} };
    if ($eid eq 'render/pointsEmit' || index($eid, 'points/') == 0) {
        $eff->{outputXyz}  ||= 'global_xyz';
        $eff->{outputVel}  ||= 'global_vel';
        $eff->{outputRgba} ||= 'global_rgba';
    }
}

sub main {
    my $check_only = grep { $_ eq '--check' } @ARGV;
    my $ref_repo;
    for my $i (0 .. $#ARGV) {
        if ($ARGV[$i] eq '--reference' && $i < $#ARGV) {
            $ref_repo = $ARGV[$i + 1];
        }
    }
    $ref_repo ||= $ENV{NM_REFERENCE_ROOT}
        || abs_path(File::Spec->catdir($PROJECT_ROOT, '..', 'noisemaker-2.x'));

    my (%catalog_store, %kernel_store, %editions);
    my $temp_root = tempdir('nm-perl-legacy-1x-XXXXXX', TMPDIR => 1, CLEANUP => 1);

    for my $src (@SOURCES) {
        my ($version, $revision) = ($src->{version}, $src->{revision});
        my $resolved = _run_capture('git', '-C', $ref_repo, 'rev-parse', "${revision}^{commit}");
        $resolved =~ s/\s+\z//;
        die "revision mismatch for $version: $resolved != $revision\n" unless $resolved eq $revision;

        my $tree_dir = File::Spec->catdir($temp_root, "rev-$version");
        _extract_revision($ref_repo, $revision, $tree_dir);
        my $manifest_digest = _compute_effects_tree_digest($tree_dir);
        my $raw_json = _run_capture(
            'node', '--input-type=module', '-e', $NODE_DUMP_SCRIPT,
            $tree_dir, $JSON_CANON->encode(\@NAMESPACES), $JSON_CANON->encode([sort keys %RENDER_ALLOWLIST])
        );
        my $raw_effects = $JSON_CANON->decode($raw_json);

        my (%edition_effects, %edition_kernels);
        for my $eid (sort keys %$raw_effects) {
            my $eff = $raw_effects->{$eid};
            _add_iteration_metadata($eid, $eff);
            assert_supported_portable_definition($eff, $eid);
            Math::Fractal::Noisemaker::Transpiler::Build::_resolve_shared_enums($eff->{params});
            my $defines = Math::Fractal::Noisemaker::Transpiler::Build::runtime_defines($eff->{params});
            my $source_passes = normalize_passes($eff->{passes});
            for my $p (@$source_passes) {
                for my $dname (keys %{ $p->{defines} || {} }) {
                    next if exists $defines->{$dname};
                    my $dval = $p->{defines}{$dname};
                    $defines->{$dname} = (defined $dval && $dval =~ /\A-?\d+\z/) ? 'int' : 'float';
                }
            }

            my @passes;
            for my $p (@$source_passes) {
                my $key = Math::Fractal::Noisemaker::Transpiler::Build::_key($eid, $p->{program});
                my $glsl = $eff->{programs}{ $p->{program} };
                if ($p->{drawMode} || !defined $glsl) {
                    if ($p->{drawMode}) {
                        my %rec = (
                            name     => $p->{name},
                            program  => $p->{program},
                            key      => undef,
                            inputs   => ($p->{inputs} || {}),
                            outputs  => _pass_outputs($p),
                            uniforms => ($p->{uniforms} || {}),
                        );
                        for my $f (qw(repeat blend clear drawMode count countUniform type entryPoint drawBuffers conditions viewport)) {
                            $rec{$f} = $p->{$f} if defined $p->{$f};
                        }
                        push @passes, \%rec;
                        next;
                    }
                    die "$version: missing shader source for $key\n";
                }

                my $kinput = $JSON_CANON->encode({
                    eid     => $eid,
                    program => $p->{program},
                    defines => $defines,
                    glsl    => $glsl,
                });
                my $khash = substr(Digest::SHA::sha256_hex($kinput), 0, 16);
                if (!exists $kernel_store{$khash}) {
                    my $perl_src = eval {
                        my $norm = normalize($glsl, $defines, $key);
                        my $ast  = parse($norm->{source}, $glsl);
                        emit_perl($ast, $norm->{outputs}, $norm->{varyings}, $eid, { constant_divisors => $defines });
                    };
                    die "$version $key compile failed: $@" unless defined $perl_src;
                    Math::Fractal::Noisemaker::KernelCache::load_kernel($perl_src, "$version:$key");
                    $kernel_store{$khash} = $perl_src;
                }
                $edition_kernels{$key} = $khash;

                my %rec = (
                    name     => $p->{name},
                    program  => $p->{program},
                    key      => $key,
                    inputs   => ($p->{inputs} || {}),
                    outputs  => _pass_outputs($p),
                    uniforms => ($p->{uniforms} || {}),
                );
                for my $f (qw(repeat blend clear drawMode count countUniform type entryPoint drawBuffers conditions viewport)) {
                    $rec{$f} = $p->{$f} if defined $p->{$f};
                }
                push @passes, \%rec;
            }

            die "$version: no renderable passes for $eid\n" unless @passes;
            my $meta_rec = {
                namespace  => ($eff->{namespace} || (split m{/}, $eid, 2)[0]),
                func       => $eff->{func},
                kind       => Math::Fractal::Noisemaker::Transpiler::Build::infer_kind($eff),
                domain     => _infer_domain($eid),
                params     => $eff->{params},
                paramOrder => ($eff->{paramOrder} || [sort keys %{ $eff->{params} }]),
                textures   => ($eff->{textures} || {}),
                passes     => \@passes,
            };
            $meta_rec->{externalTexture} = $eff->{externalTexture} if $eff->{externalTexture};
            $meta_rec->{iterated} = JSON::PP::true if $eff->{iterated};
            $meta_rec->{loopRole} = 'begin' if $eid eq 'render/loopBegin';
            $meta_rec->{loopRole} = 'end'   if $eid eq 'render/loopEnd';
            for my $f (qw(outputTex outputTex3d outputGeo outputXyz outputVel outputRgba
                          cooperatingGroups starter tiling samplingRadius loopLevel paramAliases format version)) {
                $meta_rec->{$f} = $eff->{$f} if defined $eff->{$f};
            }

            my $dhash = substr(Digest::SHA::sha256_hex($JSON_CANON->encode($meta_rec)), 0, 16);
            $catalog_store{$dhash} ||= $meta_rec;
            $edition_effects{$eid} = $dhash;
        }

        $editions{$version} = {
            version              => $version,
            revision             => $revision,
            sourceManifestDigest => $manifest_digest,
            effects              => \%edition_effects,
            kernels              => \%edition_kernels,
        };
    }

    my %expected_files = (
        'editions.json' => $JSON_PRETTY->encode({ lineMap => \%LINE_MAP, editions => \%editions }),
        'catalog.json'  => $JSON_PRETTY->encode(\%catalog_store),
    );
    for my $khash (sort keys %kernel_store) {
        $expected_files{"kernels/$khash.pl"} = Encode::encode('UTF-8', $kernel_store{$khash});
    }

    if ($check_only) {
        for my $rel (sort keys %expected_files) {
            my $full = File::Spec->catfile($OUTPUT_DIR, split m{/}, $rel);
            die "missing legacy 1.x artifact: $rel\n" unless -f $full;
            open my $fh, '<:raw', $full or die "cannot read $full: $!\n";
            local $/;
            my $actual = <$fh>;
            close $fh;
            die "legacy 1.x artifact drift: $rel\n" unless $actual eq $expected_files{$rel};
        }
        my $kdir = File::Spec->catdir($OUTPUT_DIR, 'kernels');
        opendir my $dh, $kdir or die "cannot open $kdir: $!\n";
        my @actual_k = sort map { "kernels/$_" } grep { /\.pl\z/ } readdir $dh;
        closedir $dh;
        my @expected_k = sort grep { /^kernels\// } keys %expected_files;
        die "unexpected legacy 1.x kernel files on disk\n" unless join("\0", @actual_k) eq join("\0", @expected_k);
        printf "Verified %d immutable legacy 1.x editions (%d unique definitions, %d unique kernels)\n",
            scalar(keys %editions), scalar(keys %catalog_store), scalar(keys %kernel_store);
    }
    else {
        remove_tree($OUTPUT_DIR) if -d $OUTPUT_DIR;
        for my $rel (sort keys %expected_files) {
            my $full = File::Spec->catfile($OUTPUT_DIR, split m{/}, $rel);
            make_path(dirname($full));
            open my $fh, '>:raw', $full or die "cannot write $full: $!\n";
            print $fh $expected_files{$rel};
            close $fh;
        }
        printf "Built %d immutable legacy 1.x editions (%d unique definitions, %d unique kernels)\n",
            scalar(keys %editions), scalar(keys %catalog_store), scalar(keys %kernel_store);
    }
}

main();
