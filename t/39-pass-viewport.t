use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/../scripts";

# Pass viewport geometry: an authored pass viewport scopes the pixel loop to
# its box on the attachment (cpu's runPass/runCanonicalMrtPass viewport
# handling), pixels outside the box keep the restored backdrop, a pass that
# declares `clear` starts transparent black, and omitted or zero origins
# resolve to 0 (cpu's passViewportBox null-origin coalescing).

use Math::Fractal::Noisemaker::PassRunner qw(run_pass run_pass_mrt);
use Math::Fractal::Noisemaker::Renderer ();
use Math::Fractal::Noisemaker::Runtime;
use Math::Fractal::Noisemaker::Surface;

my $rt = Math::Fractal::Noisemaker::Runtime->new;

# A kernel that records the fragment coordinates it was invoked with.
my $kernel = sub {
    my ($ctx, $out) = @_;
    $out->[0] = $ctx->{frag_coord}[0];
    $out->[1] = $ctx->{frag_coord}[1];
    $out->[2] = 0;
    $out->[3] = 1;
};

sub preset {
    my ($w, $h, $value) = @_;
    return Math::Fractal::Noisemaker::Surface->new($w, $h, [($value) x ($w * $h * 4)]);
}

# Partial box: viewport x=1 y=1 w=2 h=1 on a 4x3 attachment. Authored y=0
# addresses the bottom row, so the top-down row range is [height - y - h,
# height - y) = row 1 only, and the column range is [x, x + w) = 1 .. 2.
{
    my $dest = preset(4, 3, 7);
    run_pass($kernel, Math::Fractal::Noisemaker::Ctx->new(rt => $rt),
        4, 3, { x => 1, y => 1, w => 2, h => 1 }, $dest);
    my $d = $dest->data;
    # Pixels inside the box carry their fragment coordinates. Authored y=1 on
    # a 3-row attachment addresses the middle row, whose fragment y is 1.5.
    is_deeply([@$d[(1 * 4 + 1) * 4 .. (1 * 4 + 1) * 4 + 3]], [1.5, 1.5, 0, 1],
        'box pixel (col 1, authored y=1) holds fragCoord');
    is_deeply([@$d[(1 * 4 + 2) * 4 .. (1 * 4 + 2) * 4 + 3]], [2.5, 1.5, 0, 1],
        'box pixel (col 2, authored y=1) holds fragCoord');
    # Pixels outside the box keep the restored backdrop.
    is($d->[0], 7, 'pixel outside the box (top-left) is preserved');
    is($d->[(2 * 4 + 3) * 4], 7, 'pixel outside the box (bottom-right) is preserved');
    is($d->[(0 * 4 + 1) * 4], 7, 'pixel outside the box (row 0) is preserved');
    is($d->[(1 * 4 + 0) * 4], 7, 'pixel left of the box is preserved');
    is($d->[(1 * 4 + 3) * 4], 7, 'pixel right of the box is preserved');
}

# Authored y=0 is the bottom row: viewport spanning the full width and one row
# at y=0 writes only the bottom row, whose fragment y is 0.5.
{
    my $dest = preset(4, 3, 7);
    run_pass($kernel, Math::Fractal::Noisemaker::Ctx->new(rt => $rt),
        4, 3, { x => 0, y => 0, w => 4, h => 1 }, $dest);
    my $d = $dest->data;
    for my $x (0 .. 3) {
        is_deeply([@$d[(2 * 4 + $x) * 4 .. (2 * 4 + $x) * 4 + 3]], [$x + 0.5, 0.5, 0, 1],
            "bottom-row pixel col $x holds fragCoord y=0.5");
        is($d->[($x) * 4], 7, "top-row pixel col $x is preserved");
        is($d->[(1 * 4 + $x) * 4], 7, "middle-row pixel col $x is preserved");
    }
}

# MRT: every destination shares the pixel loop, so the box confines each one.
# The MRT kernel writes one 4-float chunk per destination.
{
    my $mrt_kernel = sub {
        my ($ctx, $out) = @_;
        for (my $chunk = 0; $chunk < @$out; $chunk += 4) {
            @$out[$chunk .. $chunk + 3]
                = ($ctx->{frag_coord}[0], $ctx->{frag_coord}[1], 0, 1);
        }
    };
    my @dests = (preset(4, 2, 7), preset(4, 2, 9));
    run_pass_mrt($mrt_kernel, Math::Fractal::Noisemaker::Ctx->new(rt => $rt),
        \@dests, { x => 2, y => 0, w => 1, h => 1 });
    my ($a, $b) = map { $_->data } @dests;
    is_deeply([@$a[(1 * 4 + 2) * 4 .. (1 * 4 + 2) * 4 + 3]], [2.5, 0.5, 0, 1],
        'MRT destination 0 box pixel holds fragCoord');
    is_deeply([@$b[(1 * 4 + 2) * 4 .. (1 * 4 + 2) * 4 + 3]], [2.5, 0.5, 0, 1],
        'MRT destination 1 box pixel holds fragCoord');
    is($a->[0], 7, 'MRT destination 0 outside the box is preserved');
    is($b->[0], 9, 'MRT destination 1 outside the box is preserved');
}

# A pass declaring `clear` starts transparent black; otherwise the previous
# attachment contents restore, and a previous surface of a different shape
# restores as a clear (cpu's restorePassBackdrop).
{
    my $dest = preset(2, 2, 7);
    Math::Fractal::Noisemaker::Renderer::_restore_pass_backdrop(
        { clear => 1 }, $dest, preset(2, 2, 9));
    ok((!grep { $_ != 0 } @{ $dest->data }), 'declared clear starts transparent black');

    $dest = preset(2, 2, 7);
    my $previous = preset(2, 2, 3);
    Math::Fractal::Noisemaker::Renderer::_restore_pass_backdrop(
        { clear => 0 }, $dest, $previous);
    is_deeply($dest->data, $previous->data,
        'without clear the previous attachment contents restore');

    $dest = preset(2, 2, 7);
    Math::Fractal::Noisemaker::Renderer::_restore_pass_backdrop(
        { clear => 0 }, $dest, preset(3, 2, 3));
    ok((!grep { $_ != 0 } @{ $dest->data }),
        'a previous surface of a different shape restores as a clear');
}

# Omitted and zero origins resolve to 0 (cpu's passViewportBox), and the
# origin dimensions accept a minimum of 0.
{
    my $box = Math::Fractal::Noisemaker::Renderer::_pass_viewport_box(
        { viewport => { y => undef, h => 1 } }, 8, 6, {}, 16, 12);
    is_deeply($box, { x => 0, y => 0, w => 8, h => 1 },
        'omitted origins resolve to 0 and extents default to the destination');

    $box = Math::Fractal::Noisemaker::Renderer::_pass_viewport_box(
        { viewport => { x => 0, y => 0, w => 2.4, h => 1 } }, 8, 6, {}, 16, 12);
    is_deeply($box, { x => 0, y => 0, w => 2, h => 1 },
        'zero origins stay 0 and numeric extents round');

    $box = Math::Fractal::Noisemaker::Renderer::_pass_viewport_box(
        { viewport => { width => '50%', height => '50%' } }, 8, 6, {}, 16, 12);
    is_deeply($box, { x => 0, y => 0, w => 8, h => 6 },
        'percent extents resolve against the render size');
}

done_testing();
