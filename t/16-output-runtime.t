use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Scalar::Util qw(refaddr);
use JSON::PP ();

use Math::Fractal::Noisemaker::CpuFrameExportAdapter;
use Math::Fractal::Noisemaker::FrameExportQueue;
use Math::Fractal::Noisemaker::Renderer;
use Math::Fractal::Noisemaker::SinkManager;
use Math::Fractal::Noisemaker::Surface;

{
    package Local::Sink;

    sub new {
        my ($class, %args) = @_;
        return bless { events => [], result => 1, %args }, $class;
    }

    sub configure {
        my ($self, $descriptor) = @_;
        push @{ $self->{events} }, ['configure', { %$descriptor }];
    }

    sub submit {
        my ($self, $frame, $timestamp) = @_;
        push @{ $self->{events} }, ['submit', $frame, $timestamp];
        return $self->{on_submit}->($self, $frame, $timestamp) if $self->{on_submit};
        die $self->{error} if $self->{error};
        return $self->{result};
    }

    sub defer_render {
        my ($self) = @_;
        push @{ $self->{events} }, ['defer_render'];
        return $self->{on_defer}->($self) if $self->{on_defer};
        die $self->{defer_error} if $self->{defer_error};
        return $self->{defer_result} if exists $self->{defer_result};
        return 0;
    }

    sub close {
        my ($self, $options) = @_;
        push @{ $self->{events} }, ['close', $options];
        die $self->{close_error} if $self->{close_error};
    }
}

{
    package Local::CamelSink;
    our @ISA = qw(Local::Sink);

    sub deferRender {
        my ($self) = @_;
        push @{ $self->{events} }, ['deferRender'];
        return $self->{on_defer}->($self) if $self->{on_defer};
        die $self->{defer_error} if $self->{defer_error};
        return $self->{defer_result} if exists $self->{defer_result};
        return 0;
    }
}

{
    package Local::MinimalSink;

    sub new {
        my ($class, %args) = @_;
        return bless { events => [], %args }, $class;
    }

    sub configure {
        my ($self, $descriptor) = @_;
        push @{ $self->{events} }, ['configure', { %$descriptor }];
    }

    sub submit {
        my ($self, $frame, $timestamp) = @_;
        push @{ $self->{events} }, ['submit', $frame, $timestamp];
        return 1;
    }

    sub close {
        my ($self, $options) = @_;
        push @{ $self->{events} }, ['close', $options];
    }
}


{
    package Local::Adapter;

    sub new { bless { slots => [] }, shift }

    sub create_slot {
        my ($self, $index, $descriptor) = @_;
        die "slot creation failed\n" if defined $self->{create_error} && $self->{create_error} == $index;
        my $slot = { index => $index, descriptor => $descriptor, ready => 0, destroys => 0 };
        push @{ $self->{slots} }, $slot;
        return $slot;
    }

    sub begin {
        my ($self, $slot, $value, $timestamp) = @_;
        $slot->{ready} = 0;
        $slot->{value} = $value;
    }

    sub poll { $_[1]{ready} }
    sub read { $_[1]{value} }

    sub destroy_slot {
        my ($self, $slot) = @_;
        $slot->{destroys}++;
        die "destroy $slot->{index} failed\n"
            if defined $self->{destroy_error} && $self->{destroy_error} == $slot->{index};
    }
}

subtest 'SinkManager configures current and later sinks' => sub {
    my $first = Local::Sink->new;
    my $later = Local::Sink->new;
    my $manager = Math::Fractal::Noisemaker::SinkManager->new;
    my $descriptor = { width => 2, height => 3 };

    $manager->add($first);
    $manager->configure($descriptor);
    $manager->add($later);

    is_deeply($first->{events}, [['configure', $descriptor]], 'current sink configured');
    is_deeply($later->{events}, [['configure', $descriptor]], 'later sink configured immediately');
};

subtest 'SinkManager isolates failures and counts outcomes' => sub {
    my @reported;
    my $manager = Math::Fractal::Noisemaker::SinkManager->new(on_error => sub {
        my ($error, $sink) = @_;
        push @reported, [$error, $sink];
        die "reporter failed\n";
    });
    my $accepted = Local::Sink->new(result => 1);
    my $dropped = Local::Sink->new(result => 0);
    my $failed = Local::Sink->new(error => "sink failed\n");
    my $later = Local::Sink->new(result => 1);
    $manager->add($_) for ($accepted, $dropped, $failed, $later);

    eval { $manager->submit(Math::Fractal::Noisemaker::Surface->new(1, 1), 10) };
    is($@, '', 'sink and reporter failures are isolated');
    is_deeply($manager->stats_for($accepted), { accepted => 1, dropped => 0, failed => 0 }, 'accepted counted');
    is_deeply($manager->stats_for($dropped), { accepted => 0, dropped => 1, failed => 0 }, 'drop counted');
    is_deeply($manager->stats_for($failed), { accepted => 0, dropped => 0, failed => 1 }, 'failure counted');
    is_deeply($manager->stats_for($later), { accepted => 1, dropped => 0, failed => 0 }, 'later sink still called');
    is($reported[0][0], "sink failed\n", 'failure reported');
    is($reported[0][1], $failed, 'failing sink reported by identity');
};

subtest 'SinkManager supports reentrant removal and terminal close' => sub {
    my $manager = Math::Fractal::Noisemaker::SinkManager->new;
    my $self_removing = Local::Sink->new;
    $self_removing->{on_submit} = sub { $manager->remove($self_removing); return 1 };
    my $later = Local::Sink->new;
    $manager->add($self_removing);
    $manager->add($later);

    $manager->submit(Math::Fractal::Noisemaker::Surface->new(1, 1), 20);

    is_deeply([map { $_->[0] } @{ $self_removing->{events} }], ['submit', 'close'], 'self-removing sink closed');
    is_deeply([map { $_->[0] } @{ $later->{events} }], ['submit'], 'later sink was not skipped');
    ok(!defined $manager->stats_for($self_removing), 'removed stats deleted');

    my $first = Local::Sink->new(close_error => "first close failed\n");
    my $second = Local::Sink->new;
    my $closing = Math::Fractal::Noisemaker::SinkManager->new;
    $closing->add($first);
    $closing->add($second);
    my $stats = $closing->stats;
    eval { $closing->close({ backendLost => 1 }) };
    like($@, qr/first close failed/, 'first close error rethrown');
    is_deeply([map { $_->[0] } @{ $second->{events} }], ['close'], 'later sink still closed');
    is(refaddr($closing->stats), refaddr($stats), 'close preserves stats collection identity');
    is_deeply($stats, {}, 'close clears retained stats collection');
    eval { $closing->close };
    is($@, '', 'second close is inert');
    eval { $closing->add(Local::Sink->new) };
    like($@, qr/closed/, 'closed manager rejects later sinks');
};

subtest 'FrameExportQueue enforces bounds, backpressure, context, and reuse' => sub {
    eval { Math::Fractal::Noisemaker::FrameExportQueue->new(Local::Adapter->new, slots => 1) };
    like($@, qr/2 through 8/, 'slot lower bound enforced');
    my $adapter = Local::Adapter->new;
    my $queue = Math::Fractal::Noisemaker::FrameExportQueue->new($adapter, slots => 2);
    my @completed;
    my $context = { sequence => 7 };
    $queue->configure({ width => 1, height => 1 });

    ok($queue->enqueue('one', 10, sub { push @completed, [@_] }, $context), 'first frame accepted');
    ok($queue->enqueue('two', 20, sub { }), 'second frame accepted');
    ok(!$queue->enqueue('overflow', 30, sub { }), 'overflow dropped');
    $adapter->{slots}[0]{ready} = 1;
    $queue->poll;

    is_deeply($completed[0], ['one', 10, $context], 'callback receives frame, timestamp, and context');
    ok($queue->enqueue('replacement', 40, sub { }), 'released slot reused');
    is_deeply($queue->stats, { accepted => 3, dropped => 1, completed => 1, failed => 0 }, 'queue stats stable');
};

subtest 'FrameExportQueue isolates callback failures and rolls back configuration' => sub {
    my @errors;
    my $adapter = Local::Adapter->new;
    my $queue = Math::Fractal::Noisemaker::FrameExportQueue->new(
        $adapter, slots => 2, on_error => sub { push @errors, $_[0] },
    );
    $queue->configure({ width => 1, height => 1 });
    $queue->enqueue('one', 10, sub { die "callback failed\n" });
    $adapter->{slots}[0]{ready} = 1;
    $queue->poll;
    is_deeply(\@errors, ["callback failed\n"], 'callback error reported');
    ok($queue->available, 'slot reusable after callback failure');
    is_deeply($queue->stats, { accepted => 1, dropped => 0, completed => 0, failed => 1 }, 'callback failure counted');

    my $later_adapter = Local::Adapter->new;
    my $later_queue = Math::Fractal::Noisemaker::FrameExportQueue->new($later_adapter, slots => 2);
    my @later_frames;
    $later_queue->configure({ width => 1, height => 1 });
    $later_queue->enqueue('waiting', 1, sub { push @later_frames, $_[0] });
    $later_queue->enqueue('ready', 2, sub { push @later_frames, $_[0] });
    $later_adapter->{slots}[1]{ready} = 1;
    $later_queue->poll;
    is_deeply(\@later_frames, ['ready'], 'an unready slot does not prevent later completions');

    for my $invalid_ready (2, 'ready', {}) {
        my @poll_errors;
        my $invalid_adapter = Local::Adapter->new;
        my $invalid_queue = Math::Fractal::Noisemaker::FrameExportQueue->new(
            $invalid_adapter, slots => 2, on_error => sub { push @poll_errors, $_[0] },
        );
        $invalid_queue->configure({ width => 1, height => 1 });
        my $callback_called = 0;
        $invalid_queue->enqueue('invalid', 3, sub { $callback_called++ });
        $invalid_adapter->{slots}[0]{ready} = $invalid_ready;
        $invalid_queue->poll;
        like($poll_errors[0], qr/poll must return a boolean/, 'non-boolean poll result reported');
        is($callback_called, 0, 'non-boolean poll result does not invoke callback');
        is($invalid_queue->stats->{failed}, 1, 'non-boolean poll result counted as failure');
    }

    my @numeric_zero_errors;
    my $numeric_zero_adapter = Local::Adapter->new;
    my $numeric_zero_queue = Math::Fractal::Noisemaker::FrameExportQueue->new(
        $numeric_zero_adapter, slots => 2,
        on_error => sub { push @numeric_zero_errors, $_[0] },
    );
    $numeric_zero_queue->configure({ width => 1, height => 1 });
    my @numeric_zero_frames;
    $numeric_zero_queue->enqueue('numeric zero', 4, sub { push @numeric_zero_frames, $_[0] });
    $numeric_zero_adapter->{slots}[0]{ready} = '0.0';
    $numeric_zero_queue->poll;
    is_deeply(\@numeric_zero_errors, [], 'numeric zero poll result is valid');
    is_deeply(\@numeric_zero_frames, [], 'numeric zero poll result remains pending');
    $numeric_zero_adapter->{slots}[0]{ready} = 1;
    $numeric_zero_queue->poll;
    is_deeply(\@numeric_zero_frames, ['numeric zero'], 'pending frame completes after true poll');

    my $failing = Local::Adapter->new;
    $failing->{create_error} = 1;
    my $rollback = Math::Fractal::Noisemaker::FrameExportQueue->new($failing, slots => 2);
    eval { $rollback->configure({ width => 1, height => 1 }) };
    like($@, qr/slot creation failed/, 'creation error rethrown');
    is($failing->{slots}[0]{destroys}, 1, 'partially created slot destroyed');
    ok(!$rollback->available, 'failed configuration stays unavailable');
};

subtest 'FrameExportQueue close destroys or abandons every slot once' => sub {
    my $adapter = Local::Adapter->new;
    my $queue = Math::Fractal::Noisemaker::FrameExportQueue->new($adapter, slots => 2);
    $queue->configure({ width => 1, height => 1 });
    $adapter->{destroy_error} = 0;
    eval { $queue->close };
    like($@, qr/destroy 0 failed/, 'first destroy error rethrown');
    is_deeply([map { $_->{destroys} } @{ $adapter->{slots} }], [1, 1], 'all slots destroyed once');
    eval { $queue->close };
    is($@, '', 'close remains idempotent');
    ok(!$queue->enqueue('late', 0, sub { }), 'closed queue drops late frame');

    my $lost_adapter = Local::Adapter->new;
    my $lost = Math::Fractal::Noisemaker::FrameExportQueue->new($lost_adapter, slots => 2);
    $lost->configure({ width => 1, height => 1 });
    $lost->close(backend_lost => 1);
    is_deeply([map { $_->{destroys} } @{ $lost_adapter->{slots} }], [0, 0], 'backend loss abandons slots');
};

{
    package Local::HookAdapter;

    sub new {
        my ($class, %args) = @_;
        return bless { events => [], slots => [], %args }, $class;
    }

    sub create_slot {
        my ($self, $index, $descriptor) = @_;
        my $slot = { index => $index };
        push @{ $self->{slots} }, $slot;
        $self->{on_create}->($self, $index, $slot, $descriptor) if $self->{on_create};
        return $slot;
    }

    sub begin {
        my ($self, $slot) = @_;
        $self->{on_begin}->($self, $slot) if $self->{on_begin};
    }

    sub poll {
        my ($self, $slot) = @_;
        return $self->{on_poll}->($self, $slot) if $self->{on_poll};
        return 0;
    }

    sub read {
        my ($self, $slot) = @_;
        return $self->{on_read}->($self, $slot) if $self->{on_read};
        return;
    }

    sub destroy_slot {
        my ($self, $slot) = @_;
        $self->{on_destroy}->($self, $slot) if $self->{on_destroy};
    }
}

subtest 'FrameExportQueue handles re-entrant close during configure while preserving backendLost semantics' => sub {
    my @events;
    my $queue;
    my $adapter = Local::HookAdapter->new(
        on_create => sub {
            my ($adapter, $index) = @_;
            push @events, ['create', $index];
            $queue->close;
        },
        on_destroy => sub { push @events, ['destroy', $_[1]{index}] },
    );
    $queue = Math::Fractal::Noisemaker::FrameExportQueue->new($adapter, slots => 2);
    $queue->configure({ width => 4, height => 4 });
    is_deeply(\@events, [['create', 0], ['destroy', 0]], 'closed configure destroys the just-created slot');
    is($queue->{adapter}, undef, 'adapter cleared');
    ok(!$queue->available, 'queue unavailable after reentrant close');

    my @lost_events;
    my $lost_queue;
    my $lost_adapter = Local::HookAdapter->new(
        on_create => sub {
            my ($adapter, $index) = @_;
            push @lost_events, ['create', $index];
            $lost_queue->close({ backendLost => 1 }) if $index == 1;
        },
    );
    $lost_queue = Math::Fractal::Noisemaker::FrameExportQueue->new($lost_adapter, slots => 2);
    $lost_queue->configure({ width => 4, height => 4 });
    is_deeply(\@lost_events, [['create', 0], ['create', 1]], 'backend loss abandons the created slots');
    is($lost_queue->{adapter}, undef, 'adapter cleared');
    ok(!$lost_queue->available, 'queue unavailable after backend loss');

    my @reconf_events;
    my $reconf_queue;
    my $reconf_adapter = Local::HookAdapter->new(
        on_create => sub {
            my ($adapter, $index, $slot, $descriptor) = @_;
            push @reconf_events, ['create', $index, $descriptor->{width}];
        },
        on_destroy => sub {
            push @reconf_events, ['destroy', $_[1]{index}];
            $reconf_queue->close;
        },
    );
    $reconf_queue = Math::Fractal::Noisemaker::FrameExportQueue->new($reconf_adapter, slots => 2);
    $reconf_queue->configure({ width => 4, height => 4 });
    $reconf_queue->configure({ width => 8, height => 8 });
    is_deeply(\@reconf_events, [
        ['create', 0, 4],
        ['create', 1, 4],
        ['destroy', 0],
        ['destroy', 1],
    ], 'close during reconfiguration destroy still destroys every created slot once');
    is($reconf_queue->{adapter}, undef, 'adapter cleared');
    ok(!$reconf_queue->available, 'queue unavailable after destroy-time close');
};

subtest 'FrameExportQueue handles re-entrant close during enqueue and poll' => sub {
    my @errors;
    my $queue;
    my $adapter = Local::HookAdapter->new(on_begin => sub { $queue->close });
    $queue = Math::Fractal::Noisemaker::FrameExportQueue->new(
        $adapter, slots => 2, on_error => sub { push @errors, $_[0] },
    );
    $queue->configure({ width => 4, height => 4 });
    ok(!$queue->enqueue('f', 1, sub { }), 'enqueue returns false when begin closes the queue');
    is_deeply($queue->stats, { accepted => 0, dropped => 0, completed => 0, failed => 0 }, 'stats untouched');
    is_deeply(\@errors, [], 'no error reported');

    my @throwing_errors;
    my $throwing_queue;
    my $throwing_adapter = Local::HookAdapter->new(
        on_begin => sub { $throwing_queue->close; die "begin after close\n" },
    );
    $throwing_queue = Math::Fractal::Noisemaker::FrameExportQueue->new(
        $throwing_adapter, slots => 2, on_error => sub { push @throwing_errors, $_[0] },
    );
    $throwing_queue->configure({ width => 4, height => 4 });
    ok(!$throwing_queue->enqueue('f', 2, sub { }), 'begin error after close returns false');
    is_deeply($throwing_queue->stats, { accepted => 0, dropped => 0, completed => 0, failed => 0 }, 'stats untouched');
    is_deeply(\@throwing_errors, [], 'no error reported');

    my @poll_errors;
    my $reads = 0;
    my $poll_queue;
    my $poll_adapter = Local::HookAdapter->new(
        on_poll => sub { $poll_queue->close; 1 },
        on_read => sub { $reads++ },
    );
    $poll_queue = Math::Fractal::Noisemaker::FrameExportQueue->new(
        $poll_adapter, slots => 2, on_error => sub { push @poll_errors, $_[0] },
    );
    $poll_queue->configure({ width => 4, height => 4 });
    ok($poll_queue->enqueue('f', 1, sub { }), 'frame accepted before poll');
    $poll_queue->poll;
    is($reads, 0, 'closed poll does not read');
    is_deeply(\@poll_errors, [], 'no error reported');
    is_deeply($poll_queue->stats, { accepted => 1, dropped => 0, completed => 0, failed => 0 }, 'stats untouched');

    my @read_errors;
    my @delivered;
    my $read_queue;
    my $read_adapter = Local::HookAdapter->new(
        on_poll => sub { 1 },
        on_read => sub { $read_queue->close; 'frame' },
    );
    $read_queue = Math::Fractal::Noisemaker::FrameExportQueue->new(
        $read_adapter, slots => 2, on_error => sub { push @read_errors, $_[0] },
    );
    $read_queue->configure({ width => 4, height => 4 });
    ok($read_queue->enqueue('f', 1, sub { push @delivered, $_[0] }), 'frame accepted before poll');
    $read_queue->poll;
    is_deeply(\@delivered, [], 'closed read does not deliver');
    is_deeply(\@read_errors, [], 'no error reported');
    is_deeply($read_queue->stats, { accepted => 1, dropped => 0, completed => 0, failed => 0 }, 'stats untouched');

    my @cb_delivered;
    my $cb_adapter = Local::Adapter->new;
    my $cb_queue = Math::Fractal::Noisemaker::FrameExportQueue->new($cb_adapter, slots => 2);
    $cb_queue->configure({ width => 4, height => 4 });
    $cb_queue->enqueue('first', 1, sub {
        push @cb_delivered, $_[0];
        $cb_queue->close;
    });
    $cb_queue->enqueue('second', 2, sub { push @cb_delivered, $_[0] });
    $cb_adapter->{slots}[0]{ready} = 1;
    $cb_adapter->{slots}[1]{ready} = 1;
    $cb_queue->poll;
    is_deeply(\@cb_delivered, ['first'], 'close during a callback stops later deliveries');
    is_deeply($cb_queue->stats, { accepted => 2, dropped => 0, completed => 1, failed => 0 }, 'stats untouched');

    for my $backend_lost (0, 1) {
        my @raise_errors;
        my $raise_adapter = Local::Adapter->new;
        my $raise_queue = Math::Fractal::Noisemaker::FrameExportQueue->new(
            $raise_adapter, slots => 2, on_error => sub { push @raise_errors, $_[0] },
        );
        $raise_queue->configure({ width => 4, height => 4 });
        $raise_queue->enqueue('first', 1, sub {
            $raise_queue->close($backend_lost ? { backendLost => 1 } : ());
            die "callback failed after close\n";
        });
        $raise_queue->enqueue('second', 2, sub { });
        $raise_adapter->{slots}[0]{ready} = 1;
        $raise_adapter->{slots}[1]{ready} = 1;
        $raise_queue->poll;
        is_deeply(\@raise_errors, [], "backendLost $backend_lost callback failure is not reported");
        is_deeply($raise_queue->stats, { accepted => 2, dropped => 0, completed => 0, failed => 0 }, 'stats untouched');
    }
};


sub export_bytes {
    my ($surface, $alpha_mode) = @_;
    my $queue = Math::Fractal::Noisemaker::FrameExportQueue->new(
        Math::Fractal::Noisemaker::CpuFrameExportAdapter->new, slots => 2,
    );
    my $received;
    $queue->configure({
        width => $surface->width, height => $surface->height,
        format => 'rgba8unorm', colorSpace => 'srgb', alphaMode => $alpha_mode, fps => 60,
    });
    $queue->enqueue($surface, 42, sub { $received = ${ $_[0]->data } });
    $queue->poll;
    $queue->close;
    return $received;
}

subtest 'CPU frame export preserves rows, storage identity, and alpha modes' => sub {
    my $surface = Math::Fractal::Noisemaker::Surface->new(
        1, 2, [1, 0, 0.5, 1, 0, 0.25, 1, 1],
    );
    my $queue = Math::Fractal::Noisemaker::FrameExportQueue->new(
        Math::Fractal::Noisemaker::CpuFrameExportAdapter->new, slots => 2,
    );
    my @frames;
    $queue->configure({
        width => 1, height => 2, format => 'rgba8unorm',
        colorSpace => 'srgb', alphaMode => 'straight', fps => 60,
    });
    $queue->enqueue($surface, 42, sub { push @frames, [$_[0], ${ $_[0]->data }] });
    $surface->clear([0, 1, 0, 1]);
    $queue->poll;
    my $first_frame = $frames[0][0];
    my $first_data_ref = $first_frame->data;
    $queue->enqueue($surface, 43, sub { push @frames, [$_[0], ${ $_[0]->data }] });
    $queue->poll;

    is($frames[0][1], pack('C*', 255, 0, 128, 255, 0, 64, 255, 255), 'top-down rows copied at enqueue');
    is($frames[1][1], pack('C*', (0, 255, 0, 255) x 2), 'slot bytes refreshed on reuse');
    is(refaddr($frames[1][0]), refaddr($first_frame), 'frame object is stable across slot reuse');
    is(refaddr($frames[1][0]->data), refaddr($first_data_ref), 'data storage is stable across slot reuse');

    my $alpha = Math::Fractal::Noisemaker::Surface->new(
        1, 2, [2, 0.002, 0.5, 0.25, -1, 0.5, 1.5, 0.5],
    );
    is(export_bytes($alpha, 'straight'), pack('C*', 255, 1, 128, 64, 0, 128, 255, 128), 'straight alpha');
    is(export_bytes($alpha, 'opaque'), pack('C*', 255, 1, 128, 255, 0, 128, 255, 255), 'opaque alpha');
    is(export_bytes($alpha, 'premultiplied'), pack('C*', 128, 0, 32, 64, 0, 64, 191, 128), 'premultiplied before quantization');
};

subtest 'CpuFrameExportAdapter directly handles create_slot, begin, poll, read, and destroy_slot across alpha modes' => sub {
    my $adapter = Math::Fractal::Noisemaker::CpuFrameExportAdapter->new;
    my $slot = $adapter->create_slot(
        0,
        {
            width => 2,
            height => 1,
            format => 'rgba8unorm',
            colorSpace => 'srgb',
            alphaMode => 'straight',
            fps => 30,
        },
    );
    is($slot->{index}, 0, 'slot index initialized');
    ok(!$slot->{ready}, 'slot initially not ready');
    ok(!$adapter->poll($slot), 'poll returns false before begin');

    my $frame = Math::Fractal::Noisemaker::Surface->new(2, 1, [0.5, 0.2, 0.8, 1, 0, 1, 0, 0.5]);
    $adapter->begin($slot, $frame);
    ok($adapter->poll($slot), 'poll returns true after begin');

    my $read_frame = $adapter->read($slot);
    is($read_frame->width, 2, 'read frame width');
    is($read_frame->height, 1, 'read frame height');
    is_deeply([unpack('C*', ${ $read_frame->data })], [128, 51, 204, 255, 0, 255, 0, 128], 'straight RGBA8 bytes match');
    ok(!$adapter->poll($slot), 'poll returns false after read');

    my $opaque_slot = $adapter->create_slot(
        1,
        {
            width => 1,
            height => 1,
            format => 'rgba8unorm',
            colorSpace => 'srgb',
            alphaMode => 'opaque',
            fps => 30,
        },
    );
    $adapter->begin($opaque_slot, Math::Fractal::Noisemaker::Surface->new(1, 1, [0.25, 0.5, 0.75, 0.1]));
    is_deeply([unpack('C*', ${ $adapter->read($opaque_slot)->data })], [64, 128, 191, 255], 'opaque RGBA8 bytes match');

    my $premul_slot = $adapter->create_slot(
        2,
        {
            width => 1,
            height => 1,
            format => 'rgba8unorm',
            colorSpace => 'srgb',
            alphaMode => 'premultiplied',
            fps => 30,
        },
    );
    $adapter->begin($premul_slot, Math::Fractal::Noisemaker::Surface->new(1, 1, [0.5, 1, 0.25, 0.5]));
    is_deeply([unpack('C*', ${ $adapter->read($premul_slot)->data })], [64, 128, 32, 128], 'premultiplied RGBA8 bytes match');

    $adapter->destroy_slot($slot);
    eval { $adapter->begin($slot, $frame) };
    like($@, qr/not usable/, 'begin rejects destroyed slot');
    eval { $adapter->poll($slot) };
    like($@, qr/not usable/, 'poll rejects destroyed slot');
    eval { $adapter->read($slot) };
    like($@, qr/not usable/, 'read rejects destroyed slot');

    $adapter->destroy_slot($opaque_slot);
    eval { $adapter->poll($opaque_slot) };
    like($@, qr/not usable/, 'poll rejects destroyed opaque slot');

    $adapter->destroy_slot($premul_slot);
    eval { $adapter->poll($premul_slot) };
    like($@, qr/not usable/, 'poll rejects destroyed premul slot');
};

subtest 'CPU frame export rejects extent mismatch without consuming the slot' => sub {
    my @errors;
    my $queue = Math::Fractal::Noisemaker::FrameExportQueue->new(
        Math::Fractal::Noisemaker::CpuFrameExportAdapter->new,
        slots => 2, on_error => sub { push @errors, $_[0] },
    );
    $queue->configure({
        width => 2, height => 1, format => 'rgba8unorm',
        colorSpace => 'srgb', alphaMode => 'straight', fps => 60,
    });
    ok(!$queue->enqueue(Math::Fractal::Noisemaker::Surface->new(1, 1), 0, sub { }), 'mismatch rejected');
    like($errors[0], qr/source extent 1x1 does not match configured extent 2x1/, 'extent error reported');
    is_deeply($queue->stats, { accepted => 0, dropped => 0, completed => 0, failed => 1 }, 'failure counted');
    ok($queue->available, 'slot remains reusable');
};

subtest 'CPU frame export rejects dimensions that cannot back a Surface' => sub {
    my %descriptor = (
        width => 1, height => 1, format => 'rgba8unorm',
        colorSpace => 'srgb', alphaMode => 'straight', fps => 60,
    );
    eval {
        Math::Fractal::Noisemaker::CpuFrameExportAdapter::_validate_descriptor({
            %descriptor, width => 9_007_199_254_740_992,
        });
    };
    like($@, qr/positive integer|dimensions are too large/, 'unsafe integer dimension rejected');
    eval {
        Math::Fractal::Noisemaker::CpuFrameExportAdapter::_validate_descriptor({
            %descriptor, width => 16_777_217,
        });
    };
    like($@, qr/16,777,216 pixel limit/, 'Surface pixel limit enforced before allocation');
};

subtest 'Renderer object configures sinks, submits successes, and validates before configure' => sub {
    my $renderer = Math::Fractal::Noisemaker::Renderer->new;
    my $sink = Local::Sink->new;
    $renderer->add_sink($sink);
    my $source = "search synth\nsolid(color: [0.2, 0.4, 0.6]).write(o0)\nrender(o0)";

    my $first = $renderer->render($source, width => 2, height => 1, presentation_timestamp => 100);
    my $second = $renderer->render($source, width => 2, height => 1, presentation_timestamp => 200);
    my $third = $renderer->render($source, width => 3, height => 1, presentation_timestamp => 300);
    is_deeply(
        [map { $_->[0] } @{ $sink->{events} }],
        [qw(configure submit submit configure submit)],
        'configure only changes with extent and every success submits',
    );
    is($sink->{events}[1][1], $first, 'first frame identity preserved');
    is($sink->{events}[2][1], $second, 'second frame identity preserved');
    is($sink->{events}[4][1], $third, 'third frame identity preserved');
    is_deeply($renderer->sink_manager->stats_for($sink), { accepted => 3, dropped => 0, failed => 0 }, 'renderer stats');
    my $export_queue = $renderer->create_frame_export_queue(slots => 2);
    isa_ok($export_queue, 'Math::Fractal::Noisemaker::FrameExportQueue', 'renderer creates CPU export queue');
    $export_queue->close;

    my $invalid = Math::Fractal::Noisemaker::Renderer->new;
    my $untouched = Local::Sink->new;
    $invalid->add_sink($untouched);
    for my $case (
        [width => 0, qr/width must be a positive integer/],
        [height => 0, qr/height must be a positive integer/],
        [seed => 1.5, qr/seed must be an integer/],
        [time => 'NaN', qr/time must be finite/],
    ) {
        my ($name, $value, $error) = @$case;
        eval { $invalid->render($source, $name => $value) };
        like($@, $error, "$name rejected");
    }
    is_deeply($untouched->{events}, [], 'invalid options never reach sinks');
};

subtest 'Renderer object does not submit failures and disposal is idempotent' => sub {
    my $renderer = Math::Fractal::Noisemaker::Renderer->new;
    my $sink = Local::Sink->new;
    $renderer->add_sink($sink);
    eval { $renderer->render("search filter\nread(o4).invert().write(o0)\nrender(o0)", width => 1, height => 1) };
    like($@, qr/has not been written/, 'render failure propagated');
    is_deeply([map { $_->[0] } @{ $sink->{events} }], ['configure'], 'failed render not submitted');
    $renderer->dispose;
    $renderer->dispose;
    is_deeply([map { $_->[0] } @{ $sink->{events} }], ['configure', 'close'], 'sink closed once');
    eval { $renderer->add_sink(Local::Sink->new) };
    like($@, qr/closed/, 'disposed renderer rejects sinks');
};

{
    package Local::ErrorSink;
    our @ISA = qw(Local::Sink);

    sub configure {
        my ($self, $descriptor) = @_;
        push @{ $self->{events} }, ['configure', { %$descriptor }];
        die $self->{configure_error} if $self->{configure_error};
    }

    sub onError {
        my ($self, $error) = @_;
        push @{ $self->{events} }, ['onError', $error];
        push @{ $self->{received} }, $error;
        die $self->{report_error} if $self->{report_error};
    }
}

subtest 'Renderer passes each sink its own isolated configure, defer and submit errors' => sub {
    my $failed = Local::ErrorSink->new(
        configure_error => "configure failed\n",
        error           => "submit failed\n",
        defer_error     => "defer probe failed\n",
    );
    # A sink without onError fails exactly as before: counted and isolated.
    my $silent = Local::ErrorSink->new(
        configure_error => "silent configure failed\n",
        error           => "silent submit failed\n",
    );
    # A sink whose reporter throws does not stop the render or the frame.
    my $throwing_reporter = Local::ErrorSink->new(
        configure_error => "configure failed again\n",
        report_error    => "reporter failed\n",
    );
    # A sink that does not fail sees the same calls and no report.
    my $healthy = Local::ErrorSink->new(received => []);
    my $renderer = Math::Fractal::Noisemaker::Renderer->new;
    $renderer->add_sink($_) for ($failed, $silent, $throwing_reporter, $healthy);

    my $source = "search synth\nsolid(color: [0.2, 0.4, 0.6]).write(o0)\nrender(o0)";
    my $frame = $renderer->render($source, width => 2, height => 1, presentation_timestamp => 7);
    is($renderer->should_defer_render, 0, 'defer errors stay isolated');

    is_deeply($failed->{received},
        ["configure failed\n", "submit failed\n", "defer probe failed\n"],
        'each failure reaches its own sink in throw order');
    is(scalar @{ $throwing_reporter->{received} }, 1, 'throwing reporter invoked once');
    is_deeply($healthy->{received}, [], 'healthy sink receives no report');
    is_deeply([map { $_->[0] } @{ $healthy->{events} }],
        [qw(configure submit defer_render)],
        'healthy sink configured, submitted and probed');
    is($healthy->{events}[1][2], 7, 'healthy sink sees the presentation timestamp');
    is_deeply($renderer->sink_manager->stats_for($failed),
        { accepted => 0, dropped => 0, failed => 3 }, 'failing sink counted per failure');
    is_deeply($renderer->sink_manager->stats_for($silent),
        { accepted => 0, dropped => 0, failed => 2 }, 'silent sink counted and unreported');
    is_deeply($renderer->sink_manager->stats_for($throwing_reporter),
        { accepted => 1, dropped => 0, failed => 1 }, 'throwing reporter isolated');
    is_deeply($renderer->sink_manager->stats_for($healthy),
        { accepted => 1, dropped => 0, failed => 0 }, 'healthy sink accepts');
    is($frame->width, 2, 'frame width preserved');
    is($frame->height, 1, 'frame height preserved');
};

{
    package Local::SnakeErrorSink;
    our @ISA = qw(Local::Sink);

    sub configure {
        my ($self, $descriptor) = @_;
        push @{ $self->{events} }, ['configure', { %$descriptor }];
        die $self->{configure_error} if $self->{configure_error};
    }

    sub on_error {
        my ($self, $error) = @_;
        push @{ $self->{received} }, $error;
    }
}

subtest 'Renderer forwards each error to a snake_case on_error sink' => sub {
    my $sink = Local::SnakeErrorSink->new(configure_error => "snake configure failed\n");
    my $renderer = Math::Fractal::Noisemaker::Renderer->new;
    $renderer->add_sink($sink);
    my $source = "search synth\nsolid(color: [0.2, 0.4, 0.6]).write(o0)\nrender(o0)";
    my $frame = $renderer->render($source, width => 1, height => 1);
    is_deeply($sink->{received}, ["snake configure failed\n"], 'on_error receives the sink error');
    is($frame->width, 1, 'snake sink failure leaves the frame intact');
};

subtest 'SinkManager should_defer_render checks sinks with strict boolean semantics' => sub {
    my $manager = Math::Fractal::Noisemaker::SinkManager->new;
    is($manager->should_defer_render, 0, 'empty manager does not defer');
    is($manager->shouldDeferRender, 0, 'camelCase alias works on empty manager');

    my $passive = Local::Sink->new(defer_result => 0);
    my $unsub_passive = $manager->add($passive);
    is($manager->should_defer_render, 0, 'sink returning 0 does not defer');
    $unsub_passive->();

    my $minimal = Local::MinimalSink->new;
    my $unsub_minimal = $manager->add($minimal);
    is($manager->should_defer_render, 0, 'sink without defer method does not defer');
    $unsub_minimal->();

    # Non-boolean truthy values do not trigger deferral
    for my $non_bool (2, -1, 'yes', 'true', '1.5', [1], { defer => 1 }) {
        my $sink = Local::Sink->new(defer_result => $non_bool);
        my $unsub = $manager->add($sink);
        is($manager->should_defer_render, 0, 'non-boolean value does not defer');
        $unsub->();
    }

    # Strict boolean true values trigger deferral
    for my $true_val (1, !0, \1, JSON::PP::true) {
        my $sink = Local::Sink->new(defer_result => $true_val);
        my $unsub = $manager->add($sink);
        is($manager->should_defer_render, 1, 'boolean true value triggers deferral');
        is($manager->shouldDeferRender, 1, 'camelCase alias returns true');
        $unsub->();
    }

    # CamelCase deferRender method works
    my $camel_sink = Local::CamelSink->new(defer_result => 1);
    my $unsub_camel = $manager->add($camel_sink);
    is($manager->should_defer_render, 1, 'camelCase deferRender triggers deferral');
    $unsub_camel->();

    # Closed manager returns 0 immediately
    $manager->close;
    is($manager->should_defer_render, 0, 'closed manager returns 0');
};

subtest 'SinkManager should_defer_render isolates exceptions and increments failure stats' => sub {
    my @reported;
    my $manager = Math::Fractal::Noisemaker::SinkManager->new(on_error => sub {
        my ($error, $sink) = @_;
        push @reported, [$error, $sink];
        die "reporter failed\n";
    });
    my $failing = Local::Sink->new(defer_error => "defer error\n");
    my $deferring = Local::Sink->new(defer_result => 1);
    $manager->add($failing);
    $manager->add($deferring);

    my $result;
    eval { $result = $manager->should_defer_render };
    is($@, '', 'exception during defer_render is isolated');
    is($result, 1, 'subsequent deferring sink is still evaluated');
    is($manager->stats_for($failing)->{failed}, 1, 'failing sink incremented failure count');
    is(scalar @reported, 1, 'on_error callback called once');
    like($reported[0][0], qr/defer error/, 'reported error matches thrown error');
    is($reported[0][1], $failing, 'reported sink matches failing sink');
};

subtest 'SinkManager should_defer_render supports reentrant removal' => sub {
    my $manager = Math::Fractal::Noisemaker::SinkManager->new;
    my ($unsub1, $unsub2);
    my $sink1 = Local::Sink->new(on_defer => sub {
        $unsub1->();
        return 0;
    });
    my $sink2 = Local::Sink->new(on_defer => sub {
        return 1;
    });
    $unsub1 = $manager->add($sink1);
    $unsub2 = $manager->add($sink2);

    is($manager->should_defer_render, 1, 'reentrant removal does not break iteration');
    is($manager->should_defer_render, 1, 'subsequent call sees removed sink gone');
    is_deeply([map { $_->[0] } @{ $sink1->{events} }], ['defer_render', 'close'], 'first sink was closed upon removal');
};

subtest 'Renderer should_defer_render delegates to SinkManager' => sub {
    my $renderer = Math::Fractal::Noisemaker::Renderer->new;
    is($renderer->should_defer_render, 0, 'empty renderer does not defer');
    is($renderer->shouldDeferRender, 0, 'empty renderer camelCase alias does not defer');

    my $deferring = Local::Sink->new(defer_result => 1);
    my $unsub = $renderer->add_sink($deferring);
    is($renderer->should_defer_render, 1, 'renderer defers when sink defers');
    is($renderer->shouldDeferRender, 1, 'renderer camelCase alias defers when sink defers');

    $unsub->();
    is($renderer->should_defer_render, 0, 'renderer does not defer after sink removed');

    $renderer->dispose;
    is($renderer->should_defer_render, 0, 'disposed renderer does not defer');
};

# --- canonical texture-dimension spec forms (parity with cpu textureDimension) ---
{
    my @cases = (
        [undef, undef,                   7, 'missing spec falls back'],
        ['auto', undef,                  7, "'auto' falls back"],
        ['input', undef,                 7, "'input' falls back"],
        ['screen', undef,                7, "'screen' falls back"],
        ['resolution', undef,            7, "'resolution' falls back"],
        ['100%', undef,                  7, "'100%' falls back"],
        ['50%', undef,                   4, 'percent rounds down'],
        ['40%', undef,                   3, '40% of 7 is 3'],
        ['3', undef,                     3, 'literal number'],
        [{ param => 'n' }, undef,        64, 'param spec without default uses 64'],
        [{ param => 'n', default => 5 }, undef, 5, 'param spec uses spec default'],
        [{ param => 'n', paramDefault => 9, default => 5 }, undef, 9, 'paramDefault wins over default'],
        [{ param => 'n', multiply => 2, default => 5 }, undef, 5,
            'transformed default discards the transform when param absent'],
        [{ param => 'n', power => 2, default => 5 }, undef, 5,
            'powered default discards the transform when param absent'],
        [{ param => 'n', multiply => 2, default => 5 }, 2, 4, 'multiply applies to provided param'],
        [{ param => 'n', power => 2, default => 5 }, 2, 4, 'power applies to provided param'],
        [{ param => 'n', paramDefault => 9, multiply => 2 }, undef, 18,
            'multiply applies to paramDefault without spec default'],
        [{ param => 'n', paramDefault => 9 }, undef, 9, 'paramDefault applies when param absent'],
        [{ param => 'n', multiply => 2 }, 2,  4, 'multiply applies to provided param'],
        [{ param => 'n', power => 2 },    2,  4, 'power applies to provided param'],
        [{ param => 'n', paramDefault => 9 }, 2, 2, 'provided param wins over paramDefault'],
        [{ screenDivide => 'd' }, { d => 0 },    7, 'screenDivide without param or default is 1'],
        [{ screenDivide => 'd' }, { d => 4 },    2, 'screenDivide uses provided param'],
        [{ screenDivide => 'd', default => 4 }, {}, 2, 'screenDivide ceil default'],
        [{ screenDivide => 'd', default => 0 }, {}, 7, 'non-positive screenDivide is 1'],
        [{ scale => 0.5 }, undef,                 3, 'scale floors'],
        [{ scale => 0.5, clamp => { min => 6 } }, undef, 6, 'scale clamp min'],
        [{ scale => 0.5, clamp => { max => 2 } }, undef, 2, 'scale clamp max'],
    );
    for my $case (@cases) {
        my ($spec, $n, $expect, $name) = @$case;
        my %params = ref $n ? %{ $n } : (defined $n ? (n => $n) : (d => 0));
        my $got = eval {
            Math::Fractal::Noisemaker::Renderer::_texture_dimension(
                $spec, 'width', \%params, 7, 7, {},
            );
        };
        is($got, $expect, $name) or diag("spec: $spec");
    }
    eval {
        Math::Fractal::Noisemaker::Renderer::_texture_dimension(
            { unsupported => 1 }, 'width', {}, 7, 7, {},
        );
    };
    like($@, qr/Unsupported canonical texture dimension/, 'unknown spec form is rejected');
}

{
    package AxisProbe;

    our @calls;
    sub new { my ($class, $w, $h) = @_; return bless { w => $w, h => $h }, $class }
    sub width  { my ($s) = @_; push @calls, 'width';  $s->{w} }
    sub height { my ($s) = @_; push @calls, 'height'; $s->{h} }
}

{
    my $resource = AxisProbe->new(12, 34);
    my $dest = Math::Fractal::Noisemaker::Renderer::_destination(
        { textures => { out => { width => { inputOverride => 'tex' } } } },
        'out', {}, 0, 8, undef, { tex => $resource },
    );
    is($dest->width, 12, 'inputOverride width comes from the input surface');
    is($dest->height, 8, 'height falls back to the canvas height');
}

done_testing();
