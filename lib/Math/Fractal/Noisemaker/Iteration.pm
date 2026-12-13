package Math::Fractal::Noisemaker::Iteration;

# Pure grouping and schedule helpers for stateful/particle CPU effects.

use strict;
use warnings;
use Exporter 'import';
use POSIX ();
use Scalar::Util ();

our @EXPORT_OK = qw(
    STEPS_PER_LOOP
    compute_iteration_groups
    cooperating_group_for
    group_owner_state_size
    is_particle_state_name
    iteration_delta_time
    iteration_time
    shared_global_texture
    wrap01
);

use constant STEPS_PER_LOOP => 600;

sub iteration_delta_time { 1 / STEPS_PER_LOOP }

sub wrap01 {
    my ($value) = @_;
    return $value - int($value) + ($value < 0 && $value != int($value) ? 1 : 0);
}

sub iteration_time {
    my ($time, $remaining, $legacy_1x) = @_;
    if ($legacy_1x) {
        return wrap01($time - $remaining * iteration_delta_time());
    }
    my $index = POSIX::floor($time * STEPS_PER_LOOP + 1e-6) - $remaining;
    return (($index % STEPS_PER_LOOP) + STEPS_PER_LOOP) % STEPS_PER_LOOP / STEPS_PER_LOOP;
}

sub is_particle_state_name {
    my ($name) = @_;
    return defined $name && !ref $name
        && $name =~ /\A(?:global_(?:xyz|vel|rgba|life_data)|global_.*_trail|global_[a-z]+_base_color)\z/ ? 1 : 0;
}

sub cooperating_group_for {
    my ($definition, $tex_name) = @_;
    return undef unless ref $definition eq 'HASH' && defined $tex_name && !ref $tex_name;
    my $groups = $definition->{cooperatingGroups};
    return undef unless ref $groups eq 'ARRAY';
    for my $entry (@$groups) {
        next unless ref $entry eq 'HASH' && ref $entry->{resources} eq 'HASH';
        return $entry if exists $entry->{resources}{$tex_name};
    }
    return undef;
}

my %SHARED_PARTICLE_RESOURCES = map { $_ => 1 } qw(global_xyz global_vel global_rgba);

sub _allows_legacy_builtin_group_inference {
    my ($definition) = @_;
    return 0 unless ref $definition eq 'HASH';
    return 0 if defined $definition->{cooperatingGroups}
        || defined $definition->{format}
        || defined $definition->{tiling}
        || defined $definition->{loopLevel};
    my $ns = $definition->{namespace} // '';
    return ($ns eq 'points' || $ns eq 'render') ? 1 : 0;
}

sub shared_global_texture {
    my ($definition, $tex_name, $legacy_1x) = @_;
    return 0 unless defined $tex_name && !ref $tex_name && $tex_name =~ /\Aglobal_/;
    if ($legacy_1x) {
        return ($tex_name eq 'global_accum' || is_particle_state_name($tex_name) || $tex_name =~ /\Aglobal_mesh\d+_(?:positions|normals)\z/) ? 1 : 0;
    }
    return 0 unless ref $definition eq 'HASH';
    return defined(cooperating_group_for($definition, $tex_name)) ? 1 : 0
        if ref $definition->{cooperatingGroups} eq 'ARRAY';
    return 0 unless _allows_legacy_builtin_group_inference($definition);
    return 1 if $SHARED_PARTICLE_RESOURCES{$tex_name};
    if ($tex_name eq 'global_accum') {
        my $role = $definition->{loopRole} // '';
        return ($role eq 'begin' || $role eq 'end') ? 1 : 0;
    }
    return $tex_name =~ /\Aglobal_mesh\d+_(?:positions|normals)\z/ ? 1 : 0;
}

sub _definition {
    my ($step, $effects) = @_;
    return {} unless ($step->{kind} || '') eq 'effect';
    return $effects->{ $step->{effect_id} } || {};
}

sub _declares_xyz {
    my ($step, $effects) = @_;
    my $definition = _definition($step, $effects);
    return exists(($definition->{textures} || {})->{global_xyz}) ? 1 : 0;
}

my %PARTICLE_INPUTS = map { $_ => 1 } qw(inputXyz inputVel inputRgba);

sub _references_particle_state {
    my ($step, $effects) = @_;
    my $definition = _definition($step, $effects);
    for my $pass (@{ $definition->{passes} || [] }) {
        for my $name (values %{ $pass->{inputs} || {} }, values %{ $pass->{outputs} || {} }) {
            return 1 if is_particle_state_name($name) || (defined $name && !ref $name && $PARTICLE_INPUTS{$name});
        }
    }
    return 0;
}

sub _iterated {
    my ($step, $effects) = @_;
    return _definition($step, $effects)->{iterated} ? 1 : 0;
}

# JS-coercion mirrors for the animated-input merge rule: JS reads
# `undefined > 0` as false and `undefined !== 0` as true, so a missing
# iterationCount blocks the merge while a missing speed allows it.
sub _positive_param {
    my ($value) = @_;
    return defined $value && !ref $value
        && Scalar::Util::looks_like_number($value) && $value > 0 ? 1 : 0;
}

sub _zero_param {
    my ($value) = @_;
    return defined $value && !ref $value
        && Scalar::Util::looks_like_number($value) && $value == 0 ? 1 : 0;
}

# The authority renders the whole chain every frame, and pointsEmit colors each
# agent it spawns from its input at that frame's time. An animated image
# generator (a speed parameter that is not 0) that feeds the group therefore
# re-runs with it, once per iteration (mirrors cpu's isAnimatedImageGenerator).
sub _is_animated_image_generator {
    my ($step, $effects) = @_;
    my $definition = _definition($step, $effects);
    return ($definition->{kind} || '') eq 'generator'
        && ($definition->{domain} || '') eq 'image'
        && !_iterated($step, $effects)
        && exists($step->{params}{speed})
        && !_zero_param($step->{params}{speed}) ? 1 : 0;
}

# JS-coercion mirror for the group's stateSize owner: cpu's groupOwnerStateSize
# finds the step declaring global_xyz (the group's pointsEmit owner, which an
# animated input generator may precede) and falls back to the first step.
sub group_owner_state_size {
    my ($group, $effects, $coerce) = @_;
    my $steps = $group->{steps} || [];
    return undef unless @$steps > 1;

    my $owner;
    for my $step (@$steps) {
        my $definition = _definition($step, $effects);
        if (exists(($definition->{textures} || {})->{global_xyz})) {
            $owner = $step;
            last;
        }
    }
    $owner ||= $steps->[0];
    return undef unless exists $owner->{params}{stateSize};
    my $spec = (_definition($owner, $effects)->{params} || {})->{stateSize};
    # Upstream plan params are compile-normalized, so cpu's groupOwnerStateSize
    # returns a number (x64 -> 64). The port keeps raw DSL values in the plan;
    # coerce against the owner's own spec so joining steps inherit the resolved
    # size (a joining step's spec need not share the owner's choices).
    return $coerce ? $coerce->($spec, $owner->{params}{stateSize}) : $owner->{params}{stateSize};
}

sub _positive_iterations {
    my ($step, $effects, $iteration_count) = @_;
    if (ref $iteration_count eq 'CODE') {
        my $v = $iteration_count->($step);
        return _positive_param($v);
    }
    my $params = $step->{params} || {};
    return _positive_param($params->{iterationCount}) if exists $params->{iterationCount};
    my $spec = (_definition($step, $effects)->{params} || {})->{iterationCount};
    return ref $spec eq 'HASH' ? _positive_param($spec->{default}) : 0;
}

sub compute_iteration_groups {
    my ($steps, $effects, %opt) = @_;
    $effects ||= {};
    my $legacy_1x       = $opt{legacy_1x} ? 1 : 0;
    my $iteration_count = $opt{iteration_count};
    my @groups;
    my $open;
    my $open_loop;
    my $close = sub {
        return unless $open;
        push @groups, $open;
        $open = undef;
    };
    my $with_animated_input = sub {
        my ($group_steps) = @_;
        my $previous = $groups[-1];
        if ($previous
            && @{ $previous->{steps} } == 1
            && !$previous->{iterated}
            && _is_animated_image_generator($previous->{steps}[0], $effects)
            && _positive_iterations($group_steps->[0], $effects, $iteration_count)) {
            pop @groups;
            return [ $previous->{steps}[0], @$group_steps ];
        }
        return $group_steps;
    };

    for my $step (@$steps) {
        my $kind = $step->{kind} || '';
        my $role = _definition($step, $effects)->{loopRole} || '';
        if ($open_loop) {
            die "Loop iteration group cannot cross a read/write boundary\n"
                if $kind eq 'read' || $kind eq 'write' || $kind eq 'read3d' || $kind eq 'write3d';
            die "Nested loop iteration groups are not supported\n" if $role eq 'begin';
            push @{ $open_loop->{steps} }, $step;
            if ($role eq 'end') {
                my $loop_steps = $legacy_1x ? $open_loop->{steps} : $with_animated_input->($open_loop->{steps});
                push @groups, { steps => $loop_steps, iterated => 1, loop => 1 };
                $open_loop = undef;
            }
            next;
        }
        if ($kind eq 'read' || $kind eq 'write' || $kind eq 'read3d' || $kind eq 'write3d') {
            $close->();
            push @groups, { steps => [$step], iterated => 0 };
            next;
        }
        die "loopEnd has no matching loopBegin\n" if $role eq 'end';
        if ($role eq 'begin') {
            $close->();
            $open_loop = { steps => [$step] };
            next;
        }
        if (_declares_xyz($step, $effects)) {
            $close->();
            $open = { steps => $with_animated_input->([$step]), iterated => _iterated($step, $effects) };
            next;
        }
        if ($open && _references_particle_state($step, $effects)) {
            push @{ $open->{steps} }, $step;
            next;
        }
        # The authority re-runs animated noise3d before every flow3d tick:
        # a single preceding synth3d/noise3d step with a non-zero speed joins
        # the flow3d step in one iterated group (mirrors cpu's
        # computeIterationGroups animated-input rule).
        my $previous = $groups[-1];
        if (!$open
            && ($step->{effect_id} // '') eq 'filter3d/flow3d'
            && _positive_iterations($step, $effects, $iteration_count)
            && $previous
            && @{ $previous->{steps} } == 1
            && ($previous->{steps}[0]{effect_id} // '') eq 'synth3d/noise3d'
            && !_zero_param($previous->{steps}[0]{params}{speed})) {
            pop @groups;
            push @groups, { steps => [ $previous->{steps}[0], $step ], iterated => 1 };
            next;
        }
        $close->();
        my $iterated = _iterated($step, $effects);
        my $domain   = _definition($step, $effects)->{domain} || 'image';
        my $image_history = !$legacy_1x && $iterated && $domain eq 'image';
        push @groups, {
            steps    => ($image_history ? $with_animated_input->([$step]) : [$step]),
            iterated => $iterated,
        };
    }
    die "loopBegin has no matching loopEnd\n" if $open_loop;
    $close->();
    return \@groups;
}

1;
