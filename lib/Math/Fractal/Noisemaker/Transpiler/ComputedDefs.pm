package Math::Fractal::Noisemaker::Transpiler::ComputedDefs;

# Hand-ported definitions for effects whose CDN bundle builds globals/passes
# with real JavaScript (loops, spreads) rather than literals, so the static
# extractor can't read them. The GLSL programs are still transpiled from the
# CDN; only the computed fields are reproduced here.
#
# - mixer/mashup: fallback for bundles whose globals/passes are JS-built.
# - synth/remap: builds zone0Tex..zone7Tex and zone vertex/bounds uniforms in
#   an IIFE; the std140 `data` block is packed at render time by the Renderer.
# - render/pointsBillboardRender: clones its deposit/depthKeys/depthMerge passes
#   per compile-time viewMode/blendMode/blurLayer variant in an IIFE.

use strict;
use warnings;
use Exporter 'import';
use JSON::PP ();

our @EXPORT_OK = qw(%COMPUTED_DEFS);

use constant _MASHUP_LAYERS => 8;
use constant _REMAP_ZONES   => 8;

sub _mashup {
    my %params = (
        baseTex    => { type => 'surface', default => 'none', unset => 'black' },
        layers     => { type => 'int',     default => 4,      uniform => 'layers' },
        smoothness => { type => 'float',   default => 0.1,    uniform => 'smoothness' },
    );
    my @order  = qw(baseTex layers smoothness);
    my %inputs = (source => 'baseTex');
    for my $e (0 .. _MASHUP_LAYERS - 1) {
        my $name = 'layer' . $e . 'Tex';
        $params{$name} = {
            type => 'surface', default => 'none',
            colorModeUniform => 'layer' . $e . '_active',
            unset => 'own',
        };
        $inputs{ 'layer' . $e . '_tex' } = $name;
        push @order, $name;
    }
    return {
        namespace  => 'mixer',
        func       => 'mashup',
        params     => \%params,
        paramOrder => \@order,
        passes     => [
            { name => 'render', program => 'mashup', inputs => \%inputs, outputs => { fragColor => 'outputTex' } }
        ],
        textures        => {},
        externalTexture => undef,
        tiling          => 'exact',
        loopLevel       => 'exact',
    };
}

sub _remap {
    my %params = (
        zoneCount  => { type => 'int',   default => 0,         uniform => 'zoneCount',  min => 0, max => 8 },
        bgColor    => { type => 'color', default => [0, 0, 0], uniform => 'bgColor' },
        bgAlpha    => { type => 'float', default => 1,         uniform => 'bgAlpha',    min => 0, max => 1 },
        smoothEdge => { type => 'float', default => 0.04,      uniform => 'smoothEdge', min => 0, max => 0.25 },
    );
    my @order = qw(zoneCount bgColor bgAlpha smoothEdge);
    my %inputs;
    for my $z (0 .. _REMAP_ZONES - 1) {
        my $tname = 'zone' . $z . 'Tex';
        $params{$tname} = {
            type => 'surface', default => 'none',
            colorModeUniform => 'zone' . $z . '_active',
            unset => 'own',
            ui => {
                label => 'zone ' . ($z + 1) . ' source',
                category => 'input',
                enabledBy => { param => 'zoneCount', gt => $z },
                control => 'surface',
            },
        };
        push @order, $tname;
        for my $entry (
            [ "zone${z}_count",  { type => 'int',   default => 0,            uniform => "zone${z}_count",  min => 0, max => 64 } ],
            [ "zone${z}_alpha",  { type => 'float', default => 1,            uniform => "zone${z}_alpha",  min => 0, max => 1 } ],
            [ "zone${z}_bounds", { type => 'vec4',  default => [0, 0, 1, 1], uniform => "zone${z}_bounds" } ],
        ) {
            $params{ $entry->[0] } = $entry->[1];
            push @order, $entry->[0];
        }
        for my $v (0 .. 31) {
            my $vname = "zone${z}_v${v}";
            $params{$vname} = { type => 'vec4', default => [0, 0, 0, 0], uniform => $vname };
            push @order, $vname;
        }
        $inputs{ 'zone' . $z . '_tex' } = $tname;
    }
    return {
        namespace  => 'synth',
        func       => 'remap',
        params     => \%params,
        paramOrder => \@order,
        passes     => [
            { name => 'render', program => 'remap', inputs => \%inputs, outputs => { fragColor => 'outputTex' } }
        ],
        textures        => {},
        externalTexture => undef,
        tiling          => 'exact',
        loopLevel       => 'exact',
    };
}

sub _points_billboard_render {
    my %params = (
        shapeMode => {
            type => 'int', default => 1, min => 0, max => 7, uniform => 'shapeMode', randMin => 1,
            choices => { texture => 0, circle => 1, ring => 2, square => 3, diamond => 4, triangle => 5, star => 6, soft => 7 },
            ui => { label => 'shape', control => 'dropdown', category => 'source' },
        },
        spriteTex => {
            type => 'surface', default => 'none', unset => 'black',
            ui => { label => 'sprite', category => 'input', enabledBy => { param => 'shapeMode', eq => 0 }, control => 'surface' },
        },
        blendMode => {
            type => 'int', default => 0, uniform => 'blendMode',
            choices => { additive => 0, alpha => 1 },
            ui => { label => 'blend', control => 'dropdown', category => 'visual' },
        },
        depositOpacity => {
            type => 'float', default => 20, min => 1, max => 100, uniform => 'depositOpacity',
            ui => { label => 'opacity', control => 'slider', category => 'visual' },
        },
        pointSize => {
            type => 'float', default => 8, min => 1, max => 64, uniform => 'pointSize',
            ui => { label => 'point size', control => 'slider', category => 'visual' },
        },
        sizeVariation => {
            type => 'float', default => 0, min => 0, max => 100, uniform => 'sizeVariation',
            ui => { label => 'size variation', control => 'slider', category => 'visual' },
        },
        rotationVar => {
            type => 'float', default => 0, min => 0, max => 100, uniform => 'rotationVar',
            ui => { label => 'rot variation', control => 'slider', category => 'visual' },
        },
        seed => {
            type => 'int', default => 42, min => 0, max => 1000, uniform => 'seed',
            ui => { label => 'seed', control => 'slider', category => 'visual' },
        },
        density => {
            type => 'float', default => 50, min => 0, max => 100, uniform => 'density',
            ui => { label => 'density', control => 'slider', category => 'visual' },
        },
        intensity => {
            type => 'float', default => 75, min => 0, max => 100, uniform => 'intensity',
            ui => { label => 'trail intensity', control => 'slider', category => 'visual' },
        },
        inputIntensity => {
            type => 'float', default => 10.15, min => 0, max => 100, randMin => 50, uniform => 'inputIntensity',
            ui => { label => 'input mix', control => 'slider', category => 'visual' },
        },
        viewMode => {
            type => 'int', default => 0, min => 0, max => 2, uniform => 'viewMode',
            choices => { flat => 0, ortho => 1, perspective => 2 },
            ui => { label => 'view', control => 'dropdown', category => 'view' },
        },
        rotation => {
            type => 'vec3', default => [17.1887, 0, 0], min => 0, max => 360, uniform => 'rotation',
            ui => { label => 'rotation', control => 'vector3', category => 'view', enabledBy => 'viewMode' },
        },
        translation => {
            type => 'vec3', default => [0, 0, 0], min => -100, max => 100, uniform => 'translation',
            ui => { label => 'translation', control => 'vector3', category => 'view', enabledBy => 'viewMode' },
        },
        zoom => {
            type => 'float', default => 0.8, min => 0.01, max => 100, step => 0.01, uniform => 'zoom',
            ui => { label => 'zoom', control => 'slider', category => 'view', enabledBy => 'viewMode' },
        },
        sizeDistance => {
            type => 'float', default => 0, min => 0, max => 12.5, step => 0.025, uniform => 'sizeDistance',
            ui => { label => 'size fade distance', control => 'slider', category => 'distance', enabledBy => 'viewMode' },
        },
        brightnessDistance => {
            type => 'float', default => 0, min => 0, max => 12.5, step => 0.025, uniform => 'brightnessDistance',
            ui => { label => 'brightness fade distance', control => 'slider', category => 'distance', enabledBy => 'viewMode' },
        },
        aperture => {
            type => 'float', default => 0, min => 0, max => 20, step => 0.1, uniform => 'aperture',
            ui => { label => 'aperture', control => 'slider', category => 'focus', enabledBy => 'viewMode' },
        },
        focalDistance => {
            type => 'float', default => 2, min => 0, max => 12.5, step => 0.025, uniform => 'focalDistance',
            ui => { label => 'focal dist', control => 'slider', category => 'focus',
                    enabledBy => { and => ['viewMode', { param => 'aperture', gt => 0 }] } },
        },
        stateSize => {
            type => 'int', default => 256, uniform => 'stateSize',
            ui => { control => JSON::PP::false },
        },
    );
    my @order = qw(
        shapeMode spriteTex blendMode depositOpacity pointSize sizeVariation rotationVar seed
        density intensity inputIntensity viewMode rotation translation zoom
        sizeDistance brightnessDistance aperture focalDistance stateSize
    );
    my %deposit_inputs = (
        xyzTex        => 'global_xyz',
        rgbaTex       => 'global_rgba',
        orderTex      => 'depthOrderA',
        spriteTex     => 'spriteTex',
        spriteMeanTex => 'spriteMean',
    );
    my $make_deposit_uniforms = sub {
        my ($blur_layer) = @_;
        return {
            shapeMode          => 'shapeMode',
            blendMode          => 'blendMode',
            blurLayer          => $blur_layer,
            depositOpacity     => 'depositOpacity',
            density            => 'density',
            pointSize          => 'pointSize',
            sizeVariation      => 'sizeVariation',
            rotationVar        => 'rotationVar',
            seed               => 'seed',
            viewMode           => 'viewMode',
            rotation           => 'rotation',
            translation        => 'translation',
            zoom               => 'zoom',
            sizeDistance       => 'sizeDistance',
            brightnessDistance => 'brightnessDistance',
            aperture           => 'aperture',
            focalDistance      => 'focalDistance',
        };
    };

    my @passes;
    for my $vm (1, 2) {
        push @passes, {
            name => "depthKeys_$vm", type => 'compute', program => 'depthKeys',
            conditions => {
                runIf  => [ { uniform => 'blendMode', equals => 1 }, { uniform => 'viewMode', equals => $vm } ],
                skipIf => [ { uniform => 'viewMode', equals => 0 } ],
            },
            inputs   => { xyzTex => 'global_xyz' },
            uniforms => { viewMode => 'viewMode', rotation => 'rotation', translation => 'translation' },
            outputs  => { fragColor => 'depthOrderA' },
            defines  => { VIEW_MODE => $vm },
        };
    }
    for my $stage (0 .. 21) {
        my $in_tex  = ($stage % 2 == 0) ? 'depthOrderA' : 'depthOrderB';
        my $out_tex = ($stage % 2 == 0) ? 'depthOrderB' : 'depthOrderA';
        push @passes, {
            name => "depthMerge$stage", type => 'compute', program => 'depthMerge',
            conditions => {
                runIf  => [ { uniform => 'blendMode', equals => 1 } ],
                skipIf => [ { uniform => 'viewMode', equals => 0 } ],
            },
            inputs   => { orderTex => $in_tex },
            uniforms => { runLength => 1 << $stage },
            outputs  => { fragColor => $out_tex },
        };
    }
    push @passes,
        {
            name => 'spriteMeanTiles', type => 'compute', program => 'spriteMeanTiles',
            conditions => {
                runIf  => [ { uniform => 'shapeMode', equals => 0 } ],
                skipIf => [ { uniform => 'aperture', equals => 0 }, { uniform => 'viewMode', equals => 0 } ],
            },
            inputs   => { spriteTex => 'spriteTex' },
            uniforms => { shapeMode => 'shapeMode', aperture => 'aperture', viewMode => 'viewMode' },
            outputs  => { fragColor => 'spriteMeanTiles' },
        },
        {
            name => 'spriteMean', type => 'compute', program => 'spriteMean',
            conditions => {
                skipIf => [ { uniform => 'aperture', equals => 0 }, { uniform => 'viewMode', equals => 0 } ],
            },
            inputs   => { tilesTex => 'spriteMeanTiles' },
            uniforms => { shapeMode => 'shapeMode', aperture => 'aperture', viewMode => 'viewMode' },
            outputs  => { fragColor => 'spriteMean' },
        },
        {
            name => 'clearDefocus', program => 'clearDefocus',
            conditions => {
                runIf  => [ { uniform => 'blendMode', equals => 0 } ],
                skipIf => [ { uniform => 'aperture', equals => 0 }, { uniform => 'viewMode', equals => 0 } ],
            },
            uniforms => { clearValue => 0 },
            outputs  => { fragColor => 'defocus' },
        };
    for my $vm (1, 2) {
        push @passes, {
            name => "depositDefocus_$vm", program => 'deposit',
            drawMode => 'billboards', count => 'input', blend => JSON::PP::true, key => undef,
            conditions => {
                runIf  => [ { uniform => 'blendMode', equals => 0 }, { uniform => 'viewMode', equals => $vm } ],
                skipIf => [ { uniform => 'aperture', equals => 0 }, { uniform => 'viewMode', equals => 0 } ],
            },
            inputs   => { %deposit_inputs },
            uniforms => $make_deposit_uniforms->(1),
            outputs  => { fragColor => 'defocus' },
            defines  => { VIEW_MODE => $vm, BLEND_MODE => 0, BLUR_LAYER => 1 },
        };
    }
    push @passes,
        {
            name => 'diffuse', program => 'diffuse',
            inputs   => { trailTex => 'global_billboard_trail', defocusTex => 'defocus' },
            uniforms => { intensity => 'intensity', aperture => 'aperture', viewMode => 'viewMode', blendMode => 'blendMode' },
            outputs  => { fragColor => 'global_billboard_trail' },
        },
        {
            name => 'copy', program => 'copy',
            inputs   => { sourceTex => 'global_billboard_trail' },
            uniforms => {},
            outputs  => { fragColor => 'global_billboard_trail' },
        };
    for my $vm (0, 1, 2) {
        push @passes, {
            name => "deposit_$vm", program => 'deposit',
            drawMode => 'billboards', count => 'input', blend => JSON::PP::true, key => undef,
            conditions => {
                runIf => [ { uniform => 'blendMode', equals => 0 }, { uniform => 'viewMode', equals => $vm } ],
            },
            inputs   => { %deposit_inputs },
            uniforms => $make_deposit_uniforms->(0),
            outputs  => { fragColor => 'global_billboard_trail' },
            defines  => { VIEW_MODE => $vm, BLEND_MODE => 0, BLUR_LAYER => 0 },
        };
    }
    for my $vm (0, 1, 2) {
        push @passes, {
            name => "deposit_alpha_$vm", program => 'deposit',
            drawMode => 'billboards', count => 'input', blend => ['ONE', 'ONE_MINUS_SRC_ALPHA'], key => undef,
            conditions => {
                runIf => [ { uniform => 'blendMode', equals => 1 }, { uniform => 'viewMode', equals => $vm } ],
            },
            inputs   => { %deposit_inputs },
            uniforms => $make_deposit_uniforms->(0),
            outputs  => { fragColor => 'global_billboard_trail' },
            defines  => { VIEW_MODE => $vm, BLEND_MODE => 1, BLUR_LAYER => 0 },
        };
    }
    push @passes, {
        name => 'blend', program => 'blend',
        inputs   => { inputTex => 'inputTex', trailTex => 'global_billboard_trail' },
        uniforms => { inputIntensity => 'inputIntensity', blendMode => 'blendMode' },
        outputs  => { fragColor => 'outputTex' },
    };

    return {
        namespace  => 'render',
        func       => 'pointsBillboardRender',
        params     => \%params,
        paramOrder => \@order,
        passes     => \@passes,
        textures   => {
            depthOrderA            => { width => { param => 'stateSize', default => 256 }, height => { param => 'stateSize', default => 256 }, format => 'rgba32f' },
            depthOrderB            => { width => { param => 'stateSize', default => 256 }, height => { param => 'stateSize', default => 256 }, format => 'rgba32f' },
            spriteMeanTiles        => { width => 160, height => 160, format => 'rgba32f' },
            spriteMean             => { width => 5,   height => 5,   format => 'rgba32f' },
            defocus                => { width => '25%', height => '25%', format => 'rgba16f' },
            global_billboard_trail => { width => '100%', height => '100%', format => 'rgba16f' },
        },
        externalTexture   => undef,
        tiling            => 'none',
        tilingReason      => 'reads shared particle state buffers and scatters billboard geometry across the full frame',
        cooperatingGroups => [
            { group => 'particles', role => 'reader', resources => { global_xyz => 'read', global_rgba => 'read' } },
        ],
    };
}

our %COMPUTED_DEFS = (
    'mixer/mashup'                 => _mashup(),
    'synth/remap'                  => _remap(),
    'render/pointsBillboardRender' => _points_billboard_render(),
);

1;
