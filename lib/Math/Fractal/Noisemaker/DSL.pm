package Math::Fractal::Noisemaker::DSL;

# Polymorphic DSL front-end: tokenizer + parser + compiler.
#
# Faithful port of the (parity-proven) Python DSL modules
# noisemaker_cpu/dsl/{error,tokenizer,parser,compiler}.py, themselves ports
# of noisemaker-cpu src/dsl/*.js. compile_dsl() lowers a program to a render
# plan that Math::Fractal::Noisemaker::Renderer::render_dsl evaluates against
# the effect catalog (bundle metadata.json).
#
# Data conventions (the evaluator depends on these):
# - AST nodes are hashrefs with the same keys as the Python dicts ("kind",
#   "name", "value", "loc", "args", "argMode", "calls", "search", "bindings",
#   "chains", "render", ...); Python None -> undef, True/False -> 1/0.
# - Tokens: { type =>, lexeme =>, value =>, sourceName =>, line =>,
#   column =>, index => }.
# - compile_dsl($source, $effects, $options) returns { search => [...],
#   chains => [...], render_surface => $name }. Effect steps are
#   { kind => 'effect', effect_id =>, params => {...}, surfaces => {...},
#   loc => }.
# - Surface markers: undef = leave unbound (blank 1x1), the string
#   '@current' = bind the chain's current image, ['surface', 'oN'] = a named
#   surface (the Python port uses a tuple here).
# - Positional-arg mapping and the "accepted:" error listing use the
#   effect's paramOrder array from the metadata wherever Python used
#   list(param_specs.keys()): Perl hash order is random, and paramOrder is
#   the bundle's record of the Python/JS param dict order.
#
# Deliberate deviations from the Python source (reject-vs-accept space only;
# valid programs compile identically):
# - Python's _is_number excludes bool. Perl has no bool type (true/false lex
#   to the integers 1/0), so 1/0 pass as numbers — e.g. vec2(true, 1)
#   compiles here where Python raises. Numeric-looking DSL string literals
#   ("1") pass looks_like_number the same way.

use strict;
use warnings;
use JSON::PP     ();
use Hash::Util::FieldHash qw(fieldhash);
use Scalar::Util qw(looks_like_number);
use B ();
use Exporter 'import';

use Math::Fractal::Noisemaker::Automation qw(
    is_automation_value
    is_finite_number
    MAX_AUTOMATION_DEPTH
);
use Math::Fractal::Noisemaker::UintMath qw(fdiv);
use POSIX ();

our @EXPORT_OK = qw(tokenize_dsl parse_dsl compile_dsl is_json_null _is_number);

# JS JSON.parse(JSON.stringify(value)) maps a `let`-bound non-finite Number to
# null (-0 to 0). The compiled plan must keep that null distinct from an
# omitted parameter (which takes the catalog default), so the null value is
# carried as this singleton; the renderer validates and coerces it as JS null.
{
    package Math::Fractal::Noisemaker::DSL::JsonNull;
    use overload '0+' => sub { 0 }, '""' => sub { 'null' }, fallback => 1;
}

my $_JSON_NULL;
sub _json_null {
    $_JSON_NULL ||= bless \(my $x = 0), 'Math::Fractal::Noisemaker::DSL::JsonNull';
    return $_JSON_NULL;
}

sub is_json_null {
    return defined $_[0] && ref($_[0]) eq 'Math::Fractal::Noisemaker::DSL::JsonNull' ? 1 : 0;
}

my $_UNSUPPORTED_INPUT = bless {}, __PACKAGE__ . '::UnsupportedInput';
sub _is_unsupported_input { ref($_[0]) eq __PACKAGE__ . '::UnsupportedInput' }

sub _is_boolean_literal {
    my ($value) = @_;
    return defined $value && !ref $value && ($value eq 'true' || $value eq 'false') && Scalar::Util::isdual($value);
}


# JSON-style string quoting for diagnostic text, matching Python json.dumps
# (ascii mode mirrors ensure_ascii=True) so error messages stay byte-equal.
my $_JSON_STR = JSON::PP->new->allow_nonref->ascii;

sub _jq { $_JSON_STR->encode(defined $_[0] ? "$_[0]" : '') }

# Every internal diagnostic goes through the located error object below.
sub _throw { Math::Fractal::Noisemaker::DSL::Error->throw(@_) }

# Retain hex spelling without blessing the public AST's array references.
# Fieldhash drops entries when their arrays leave scope.
fieldhash my %_HEX_COLORS;

# ---- tokenizer (port of dsl/tokenizer.py tokenize_dsl) ----

my %KEYWORDS    = map { $_ => 1 } qw(search let render true false subchain);
my %PUNCTUATION = map { $_ => 1 } split //, '(){}[],.:=;';
my %OPERATORS   = map { $_ => 1 } split //, '+-*/';

# Names of the program's lets that the statement being compiled has not
# reached yet. Reading one before its let reports S003 (compiler.js).
my $_PENDING_NAMES;

# Stack of let names currently resolving lazily, for cycle reports
# (compiler.js evaluateValue threads a `resolving` chain).
my $_RESOLVING;

sub tokenize_dsl {
    my ($source, $options) = @_;
    $options = {} unless defined $options;
    die "DSL source must be a string\n" if !defined $source || ref $source;
    my $source_name = defined $options->{sourceName} ? $options->{sourceName} : '<dsl>';
    my @tokens;
    my $length = length $source;
    my ($index, $line, $column) = (0, 1, 1);

    my $at = sub {
        my $pos = $index + $_[0];
        return ($pos >= 0 && $pos < $length) ? substr($source, $pos, 1) : '';
    };
    my $start = sub {
        return { sourceName => $source_name, line => $line, column => $column, index => $index };
    };
    my $advance = sub {
        # At end-of-source this returns '' instead of dying (Python would
        # IndexError on e.g. a trailing backslash inside an unterminated
        # string); the enclosing loop then raises the located DslError.
        my $char = substr($source, $index, 1);
        $index++;
        if ($char eq "\n") { $line++; $column = 1 }
        else               { $column++ }
        return $char;
    };
    my $push_tok = sub {
        my ($type, $lexeme, $location, $value) = @_;
        push @tokens, { type => $type, lexeme => $lexeme, value => $value, %$location };
    };

    while ($index < $length) {
        my $char = substr($source, $index, 1);
        if ($char =~ /\s/) { $advance->(); next }
        if ($char eq '/' && $at->(1) eq '/') {
            while ($index < $length && substr($source, $index, 1) ne "\n") { $advance->() }
            next;
        }
        if ($char eq '/' && $at->(1) eq '*') {
            my $location = $start->();
            $advance->();
            $advance->();
            while ($index < $length && !(substr($source, $index, 1) eq '*' && $at->(1) eq '/')) {
                $advance->();
            }
            _throw('Unterminated block comment', $location) if $index >= $length;
            $advance->();
            $advance->();
            next;
        }

        my $location = $start->();
        if ($char eq '#') {
            my $lexeme = $advance->();
            while ($at->(0) =~ /^[0-9a-fA-F]$/) { $lexeme .= $advance->() }
            my $len = length $lexeme;
            _throw('Colors must use #RGB, #RRGGBB, or #RRGGBBAA', $location)
                unless $len == 4 || $len == 7 || $len == 9;
            $push_tok->('color', $lexeme, $location, undef);
            next;
        }
        if ($char eq '"' && $at->(1) eq '"' && $at->(2) eq '"') {
            # A triple-quoted string may span lines. The lexer keeps its
            # content raw, without escape processing, and the unparser
            # writes a multi-line string in this form.
            my $location = $start->();
            my $search_start = $index + 3;
            my $end = index($source, '"""', $search_start);
            _throw('Unterminated string', $location) if $end < 0;
            my $value = substr($source, $search_start, $end - $search_start);
            while ($index < $end + 3) { $advance->() }
            $push_tok->('string', $value, $location, $value);
            next;
        }
        if ($char eq '"' || $char eq "'") {
            my $quote = $advance->();
            my $value = '';
            while ($index < $length && substr($source, $index, 1) ne $quote) {
                if (substr($source, $index, 1) eq "\n") {
                    _throw('Unterminated string', $location);
                }
                if (substr($source, $index, 1) eq "\\") {
                    $advance->();
                    my $escaped = $advance->();
                    $value .= $escaped eq 'n' ? "\n" : $escaped eq 't' ? "\t" : $escaped;
                }
                else { $value .= $advance->() }
            }
            _throw('Unterminated string', $location) if $index >= $length;
            $advance->();
            $push_tok->('string', $value, $location, $value);
            next;
        }
        if ($char =~ /^\d$/ || ($char eq '.' && $at->(1) =~ /^\d$/)) {
            my $lexeme = '';
            while ($at->(0) =~ /^\d$/) { $lexeme .= $advance->() }
            if ($at->(0) eq '.') {
                $lexeme .= $advance->();
                while ($at->(0) =~ /^\d$/) { $lexeme .= $advance->() }
            }
            if ($at->(0) eq 'e' || $at->(0) eq 'E') {
                $lexeme .= $advance->();
                if ($at->(0) eq '+' || $at->(0) eq '-') { $lexeme .= $advance->() }
                while ($at->(0) =~ /^\d$/) { $lexeme .= $advance->() }
            }
            # Python float() rejects a truncated exponent like "1e"/"1e+";
            # mirror with a strict grammar so every DSL failure stays a
            # located DslError rather than a silent numify-to-garbage.
            _throw('Invalid numeric literal ' . _jq($lexeme), $location)
                unless $lexeme =~ /^(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?$/;
            $push_tok->('number', $lexeme, $location, 0 + $lexeme);
            next;
        }
        if ($char =~ /^[A-Za-z_]$/) {
            my $lexeme = $advance->();
            while ($at->(0) =~ /^[A-Za-z0-9_]$/) { $lexeme .= $advance->() }
            my $type =
                  $lexeme =~ /^o\d+$/ ? 'surface'
                : $KEYWORDS{$lexeme}  ? 'keyword'
                :                       'identifier';
            $push_tok->($type, $lexeme, $location, undef);
            next;
        }
        if ($PUNCTUATION{$char}) {
            $advance->();
            $push_tok->('punctuation', $char, $location, undef);
            next;
        }
        if ($OPERATORS{$char}) {
            $advance->();
            $push_tok->('operator', $char, $location, undef);
            next;
        }
        _throw('Unexpected character ' . _jq($char), $location);
    }

    push @tokens, {
        type       => 'eof',
        lexeme     => '',
        value      => undef,
        sourceName => $source_name,
        line       => $line,
        column     => $column,
        index      => $index,
    };
    return \@tokens;
}

# ---- parser (port of dsl/parser.py) ----

sub _location {
    my ($token) = @_;
    return {
        sourceName => $token->{sourceName},
        line       => $token->{line},
        column     => $token->{column},
        index      => $token->{index},
    };
}

sub _parse_color {
    my ($lexeme) = @_;
    my $hexit = substr($lexeme, 1);
    if (length($hexit) == 3) {
        $hexit = join '', map { $_ x 2 } split //, $hexit;
    }
    my @values = map { hex(substr($hexit, $_, 2)) / 255 } (0, 2, 4);
    push @values, hex(substr($hexit, 6, 2)) / 255 if length($hexit) == 8;
    $_HEX_COLORS{\@values} = 1;
    return \@values;
}

# File-scoped so the _Parser methods below share it.
my %_PRECEDENCE = ('+' => 1, '-' => 1, '*' => 2, '/' => 2);

sub parse_dsl {
    my ($source, $options) = @_;
    $options = {} unless defined $options;
    return Math::Fractal::Noisemaker::DSL::_Parser->new(tokenize_dsl($source, $options))->parse_program;
}

package Math::Fractal::Noisemaker::DSL::_Parser;

# Recursive-descent parser state — port of parser.py class _Parser. Methods
# keep the Python names; _throw/_location alias the outer package's helpers.

*_throw    = \&Math::Fractal::Noisemaker::DSL::_throw;
*_location = \&Math::Fractal::Noisemaker::DSL::_location;

# Upstream's parser evaluates arithmetic at parse time and requires numeric
# operands (toNumber in shaders/src/lang/parser.js).
sub _to_number {
    my ($node, $loc) = @_;
    if (!ref $node && defined $node && !Math::Fractal::Noisemaker::DSL::_is_boolean_literal($node)
        && Math::Fractal::Noisemaker::DSL::_is_number($node)) {
        return $node;
    }
    _throw('Expected number',
        (ref $node eq 'HASH' && defined $node->{loc}) ? $node->{loc} : $loc);
}

sub new {
    my ($class, $tokens) = @_;
    return bless { tokens => $tokens, current => 0 }, $class;
}

sub peek {
    my ($self, $offset) = @_;
    $offset = 0 unless defined $offset;
    my $tokens = $self->{tokens};
    my $i = $self->{current} + $offset;
    $i = $#$tokens if $i > $#$tokens;
    return $tokens->[$i];
}

# Note: at current == 0 this reads index -1 (the trailing eof token), the
# same wraparound Python's tokens[self.current - 1] produces.
sub previous { $_[0]{tokens}[ $_[0]{current} - 1 ] }

sub at_end { $_[0]->peek->{type} eq 'eof' }

sub check { $_[0]->peek->{type} ne 'string' && $_[0]->peek->{lexeme} eq $_[1] }

sub match {
    my ($self, @lexemes) = @_;
    return 0 if $self->peek->{type} eq 'string';
    my $lex = $self->peek->{lexeme};
    return 0 unless grep { $_ eq $lex } @lexemes;
    $self->{current}++;
    return 1;
}

sub consume {
    my ($self, $lexeme, $message) = @_;
    if (!$self->check($lexeme)) {
        _throw(defined $message ? $message : "Expected \"$lexeme\"", _location($self->peek));
    }
    my $token = $self->{tokens}[ $self->{current} ];
    $self->{current}++;
    return $token;
}

sub identifier {
    my ($self, $message) = @_;
    $message = 'Expected identifier' unless defined $message;
    my $token = $self->peek;
    _throw($message, _location($token)) unless $token->{type} eq 'identifier';
    $self->{current}++;
    return $token;
}

# `render` is both a top-level directive keyword and the real namespace that
# owns the particle emitter/render effects. Accept that keyword token only in
# a search list; it remains reserved everywhere else in the grammar.
sub search_namespace {
    my ($self) = @_;
    my $token = $self->peek;
    if ($token->{type} eq 'identifier'
        || ($token->{type} eq 'keyword' && $token->{lexeme} eq 'render')) {
        $self->{current}++;
        return $token;
    }
    _throw('Expected namespace after search', _location($token));
}

sub parse_program {
    my ($self) = @_;
    my $ast = {
        kind     => 'DslProgram',
        search   => [],
        bindings => [],
        chains   => [],
        render   => undef,
        loc      => _location($self->peek),
    };
    if ($self->match('search')) {
        while (1) {
            push @{ $ast->{search} }, $self->search_namespace->{lexeme};
            last unless $self->match(',');
        }
        $self->match(';');
    }
    while (!$self->at_end) {
        next if $self->match(';');
        if ($self->match('let')) {
            my $binding = $self->parse_binding($self->previous);
            # Upstream 9cc041d0: statement order matters. A let's planIndex is the
            # number of chain statements written before it; a chain sees only the
            # lets declared at or before its own index.
            $binding->{planIndex} = scalar @{ $ast->{chains} };
            push @{ $ast->{bindings} }, $binding;
        }
        elsif ($self->match('render')) {
            _throw('Program may only declare one render surface', _location($self->previous))
                if $ast->{render};
            my $start = $self->previous;
            $self->consume('(');
            $ast->{render} = $self->parse_surface;
            $ast->{render}{loc} = _location($start);
            $self->consume(')');
            $self->match(';');
        }
        else {
            push @{ $ast->{chains} }, $self->parse_chain;
            $self->match(';');
        }
    }
    return $ast;
}

sub parse_binding {
    my ($self, $start) = @_;
    my $name = $self->identifier('Expected binding name after let');
    $self->consume('=');
    my $value;
    if ($self->peek->{type} eq 'identifier' && $self->peek(1)->{lexeme} eq '(') {
        $value = $self->parse_call;
        $value = $self->parse_expression_chain($value)
            if ($value->{name} eq 'read' || $value->{name} eq 'read3d') && $self->is_punctuation('.');
    }
    else {
        $value = $self->parse_value_expression;
    }
    $self->match(';');
    return { kind => 'Binding', name => $name->{lexeme}, value => $value, loc => _location($start) };
}

sub parse_chain {
    my ($self) = @_;
    my $first = $self->parse_call;
    my $calls = [$first];
    while ($self->match('.')) {
        if ($self->at_subchain) {
            push @$calls, $self->parse_subchain;
        }
        elsif ($self->peek->{lexeme} eq 'write3d' && $self->peek->{type} eq 'identifier') {
            push @$calls, $self->parse_write3d;
        }
        else {
            push @$calls, $self->parse_call;
        }
    }
    return { kind => 'Chain', calls => $calls, loc => $first->{loc} };
}

# Port of upstream parseWriteCall for write3d: two positional references, a
# volume and a geometry (`write3d(vol0, geo0)`), each an identifier or a surface.
sub parse_write3d {
    my ($self) = @_;
    my $name = $self->identifier;
    $self->consume('(');
    my $reference = sub {
        my $token = $self->peek;
        if ($token->{type} eq 'surface') {
            return $self->parse_surface;
        }
        _throw('Expected surface reference', _location($token))
            unless $token->{type} eq 'identifier';
        $self->{current}++;
        return { kind => 'identifier', name => $token->{lexeme}, loc => _location($token) };
    };
    my $volume = $reference->();
    $self->consume(',');
    my $geometry = $reference->();
    my @args = map { { name => undef, value => $_, loc => $_->{loc} } } ($volume, $geometry);
    $self->parse_io_element_id(\@args);
    $self->consume(')');
    return {
        kind    => 'Call',
        name    => 'write3d',
        args    => \@args,
        argMode => 'positional',
        loc     => _location($name),
    };
}

sub parse_io_element_id {
    my ($self, $args) = @_;
    return 0 unless $self->check(',') && $self->peek(1)->{type} eq 'identifier'
        && $self->peek(1)->{lexeme} eq '_id' && $self->peek(2)->{type} eq 'punctuation'
        && $self->peek(2)->{lexeme} eq ':';
    $self->{current} += 3;
    push @$args, $self->parse_argument('_id');
    return 1;
}

sub at_subchain {
    my ($self) = @_;
    return $self->peek->{type} eq 'keyword' && $self->peek->{lexeme} eq 'subchain';
}

sub is_punctuation {
    my ($self, $lexeme) = @_;
    return $self->peek->{type} eq 'punctuation' && $self->peek->{lexeme} eq $lexeme;
}

# A chain in a value position (upstream parseChain in its 'expression' context).
# It may hold subchain blocks, and it cannot hold write() or write3d().
sub parse_expression_chain {
    my ($self, $first) = @_;
    my $calls = [$first];
    while ($self->is_punctuation('.')) {
        $self->{current}++;
        if ($self->at_subchain) {
            push @$calls, $self->parse_subchain;
            next;
        }
        my $call = $self->parse_call;
        _throw('Expected effect or IO function name', $call->{loc})
            if $call->{name} eq 'write' || $call->{name} eq 'write3d';
        push @$calls, $call;
    }
    return { kind => 'Chain', calls => $calls, loc => $first->{loc} };
}

# Port of upstream parseSubchainCall: `subchain(name: "...", id: "...") { .a() .b() }`.
# A single leading string is shorthand for `name`. Unknown keys, duplicate keys and
# a missing ',' between keys are upstream warnings (P008-P010): the program still
# compiles, an unknown key's value is discarded and the last duplicate wins. The
# body holds one or more '.'-prefixed calls and cannot hold write(), write3d() or
# another subchain, which upstream's lexer reserves as keywords.
sub parse_subchain {
    my ($self) = @_;
    my $start = $self->{tokens}[ $self->{current}++ ];
    $self->consume('(');
    my %meta = (name => undef, id => undef);
    if ($self->peek->{type} eq 'string') {
        $meta{name} = $self->{tokens}[ $self->{current}++ ]{value};
    }
    else {
        while ($self->peek->{type} eq 'identifier' && $self->peek(1)->{lexeme} eq ':') {
            my $key = $self->identifier->{lexeme};
            $self->consume(':');
            # A value that is not a string ends the arguments, so the closing ')'
            # check below reports it.
            last if $self->peek->{type} ne 'string';
            my $value = $self->{tokens}[ $self->{current}++ ]{value};
            $meta{$key} = $value if $key eq 'name' || $key eq 'id';
            $self->match(',');
        }
    }
    $self->consume(')');
    $self->consume('{');
    # The body holds at least one element, so an empty block fails on its
    # missing '.'.
    my @body;
    do {
        $self->consume('.');
        my $call = $self->parse_call;
        _throw('Expected effect or IO function name', $call->{loc})
            if $call->{name} eq 'write' || $call->{name} eq 'write3d';
        push @body, $call;
    } while (!$self->check('}'));
    $self->consume('}');
    return { kind => 'Subchain', name => $meta{name}, id => $meta{id}, body => \@body, loc => _location($start) };
}

sub parse_argument {
    my ($self, $name) = @_;
    my $start = $self->peek;
    return { name => $name, value => $self->parse_value_expression, loc => _location($start) };
}

sub parse_call {
    my ($self) = @_;
    my $name = $self->identifier('Expected effect or IO function name');
    $self->consume('(');
    my @args;
    my $mode;
    if (!$self->check(')')) {
        while (1) {
            my $is_named = $self->peek->{type} eq 'identifier' && $self->peek(1)->{lexeme} eq ':';
            _throw('write() requires a positional surface before _id', _location($self->peek))
                if $name->{lexeme} eq 'write' && $is_named && $self->peek->{lexeme} eq '_id';
            my $next_mode = $is_named ? 'named' : 'positional';
            # Upstream's parseCall sets allowMixed = true for every call: keywords claim
            # their own slots and positionals fill remaining unclaimed slots left to right.
            $mode = (defined $mode && $mode ne $next_mode) ? 'mixed' : $next_mode;
            my $arg_name;
            if ($is_named) {
                $arg_name = $self->identifier->{lexeme};
                $self->consume(':');
            }
            push @args, $self->parse_argument($arg_name);
            if ($mode eq 'positional' && $name->{lexeme} eq 'write') {
                $self->parse_io_element_id(\@args);
                last;
            }
            if ($mode eq 'positional' && ($name->{lexeme} eq 'read' || $name->{lexeme} eq 'read3d')
                && $self->parse_io_element_id(\@args)) {
                $self->match(',');
                last;
            }
            last unless $self->match(',') && !$self->check(')');
        }
    }
    $self->consume(')');
    my $call = { kind => 'Call', name => $name->{lexeme}, args => \@args, argMode => $mode, loc => _location($name) };
    return $call->{name} eq 'from' ? _from_call($call) : $call;
}

# Port of upstream transformFromInvocation: `from(namespace, effect(...))` is the
# effect call, resolved in that one namespace instead of the search order. It
# takes exactly two positional arguments, an identifier and one call; upstream's
# read(), read3d(), osc(), midi() and audio() nodes are not Call nodes. Any
# other from(...) stays a call named `from`, which no namespace defines, so the
# compiler rejects it as an unknown effect.
sub _from_call {
    my ($call) = @_;
    return $call if ($call->{argMode} // '') ne 'positional' || @{ $call->{args} } != 2;
    my ($namespace, $target) = map { $_->{value} } @{ $call->{args} };
    my $inner = (ref $target eq 'HASH' && ($target->{kind} // '') eq 'Chain' && @{ $target->{calls} } == 1)
        ? $target->{calls}[0] : undef;
    return $call
        if !ref $namespace || ($namespace->{kind} // '') ne 'identifier'
        || !ref $inner || ($inner->{kind} // '') ne 'Call'
        || grep { ($inner->{name} // '') eq $_ } ('read', 'read3d', 'write', 'write3d');
    return { %$inner, namespace => $namespace->{name} };
}

sub parse_value_expression {
    my ($self, $min_precedence) = @_;
    $min_precedence = 0 unless defined $min_precedence;
    my $left = $self->parse_value_unary;
    while ($self->peek->{type} eq 'operator') {
        my $lex = $self->peek->{lexeme};
        my $prec = exists $_PRECEDENCE{$lex} ? $_PRECEDENCE{$lex} : -1;
        last if $prec < $min_precedence;
        my $operator = $self->{tokens}[ $self->{current} ];
        $self->{current}++;
        my $op_loc = _location($operator);
        my $right = $self->parse_value_expression($_PRECEDENCE{ $operator->{lexeme} } + 1);
        # Upstream evaluates the arithmetic here and requires numeric operands;
        # a non-numeric operand reports 'Expected number' at its own location
        # (or the operator's when the operand carries none).
        my $l = _to_number($left, $op_loc);
        my $r = _to_number($right, $op_loc);
        my $op = $operator->{lexeme};
        $left = $op eq '+' ? $l + $r
            : $op eq '-' ? $l - $r
            : $op eq '*' ? $l * $r
            # JS division: n/0 -> +-Inf, 0/0 -> NaN (Perl's / dies on zero divide).
            : Math::Fractal::Noisemaker::UintMath::fdiv($l, $r);
    }
    return $left;
}

sub parse_value_unary {
    my ($self) = @_;
    if ($self->match('+')) {
        return $self->parse_value_unary;
    }
    if ($self->match('-')) {
        my $operator = $self->previous;
        my $op_loc = _location($operator);
        return -_to_number($self->parse_value_unary, $op_loc);
    }
    return $self->parse_value_primary;
}

sub parse_value_primary {
    my ($self) = @_;
    my $token = $self->peek;
    if ($token->{type} eq 'number') {
        $self->{current}++;
        return $token->{value};
    }
    if ($token->{type} eq 'string') {
        $self->{current}++;
        return $token->{value};
    }
    if ($token->{lexeme} eq 'true' || $token->{lexeme} eq 'false') {
        # Keep the public AST spelling while distinguishing true from "true".
        # Only the keyword carries a numeric value alongside its string.
        $self->{current}++;
        return Scalar::Util::dualvar($token->{lexeme} eq 'true' ? 1 : 0, $token->{lexeme});
    }
    if ($token->{type} eq 'color') {
        $self->{current}++;
        return Math::Fractal::Noisemaker::DSL::_parse_color($token->{lexeme});
    }
    if ($token->{type} eq 'surface') {
        return $self->parse_surface;
    }
    if ($self->match('[')) {
        my @values;
        if (!$self->check(']')) {
            while (1) {
                push @values, $self->parse_value_expression;
                last unless $self->match(',') && !$self->check(']');
            }
        }
        $self->consume(']');
        return \@values;
    }
    if ($self->match('(')) {
        my $value = $self->parse_value_expression;
        $self->consume(')');
        return $value;
    }
    # `Math.PI` is the one numeric constant of upstream's grammar
    # (`NumberExpr ::= Number | 'Math.PI' | ...`). Match the three-token
    # sequence `Math` `.` `PI` before the generic identifier handling.
    if ($token->{type} eq 'identifier' && $token->{lexeme} eq 'Math'
        && $self->peek(1)->{type} eq 'punctuation' && $self->peek(1)->{lexeme} eq '.'
        && $self->peek(2)->{type} eq 'identifier' && $self->peek(2)->{lexeme} eq 'PI') {
        $self->{current} += 3;
        return 4 * atan2(1, 1);
    }
    if ($token->{type} eq 'identifier') {
        $self->{current}++;
        my $name = $token->{lexeme};
        # A one-argument `read3d(vol0)` names a volume or geometry for a parameter,
        # as upstream's validator reads it. With two arguments it starts a chain.
        if (($name eq 'read3d' || $name eq 'read') && $self->is_punctuation('(')) {
            $self->{current}--;
            my $call = $self->parse_call;
            return $self->parse_expression_chain($call) if $self->is_punctuation('.');
            my @targets = grep { ($_->{name} // '') !~ /\A_(?:id|skip)\z/ } @{ $call->{args} };
            my $target = @targets == 1 ? $targets[0] : undef;
            my $value = $target && $target->{value};
            if ($name eq 'read3d') {
                return $value if ref $value eq 'HASH' && $value->{kind} eq 'identifier';
                return $self->parse_expression_chain($call);
            }
            _throw('Expected surface reference', $call->{loc})
                unless Math::Fractal::Noisemaker::DSL::_is_surface($value);
            _throw('read() surface argument must be named "surface" or "tex"', $target->{loc})
                if defined $target->{name} && $target->{name} ne 'tex' && $target->{name} ne 'surface';
            return $value;
        }
        # MIDI/audio calls are parsed only for unsupported-input warnings.
        if ($name =~ /\A(?:osc|midi|audio)\z/ && $self->peek->{lexeme} eq '(') {
            $self->{current}--;
            return $self->parse_call;
        }
        if (($name eq 'vec2' || $name eq 'vec3' || $name eq 'vec4') && $self->match('(')) {
            my @values;
            if (!$self->check(')')) {
                while (1) {
                    push @values, $self->parse_value_expression;
                    last unless $self->match(',') && !$self->check(')');
                }
            }
            $self->consume(')');
            return { kind => 'vector', width => 0 + substr($name, -1), values => \@values, loc => _location($token) };
        }
        # (upstream `Expr ::= Chain`), for example `tex: solid(color: #f00)`.
        if ($self->is_punctuation('(')) {
            $self->{current}--;
            return $self->parse_expression_chain($self->parse_call);
        }
        my $path = $name;
        while ($self->match('.')) {
            $path .= '.' . $self->identifier('Expected enum member')->{lexeme};
        }
        return { kind => 'identifier', name => $path, loc => _location($token) };
    }
    _throw('Expected DSL value', _location($token));
}

sub parse_surface {
    my ($self) = @_;
    my $token = $self->peek;
    _throw('Expected surface reference', _location($token)) unless $token->{type} eq 'surface';
    $self->{current}++;
    my $index = 0 + substr($token->{lexeme}, 1);
    if ($index < 0 || $index > 7) {
        _throw('Surface reference must be o0 through o7', _location($token));
    }
    return { kind => 'surface', name => $token->{lexeme}, loc => _location($token) };
}

package Math::Fractal::Noisemaker::DSL;

# ---- compiler (port of dsl/compiler.py) ----
#
# Resolves each call against the effect catalog, merges `let` partials,
# evaluates value expressions/bindings, and lowers every chain into a flat
# list of read/write/effect steps. Effect steps split arguments into value
# params (handed to render_effect, which coerces + fills defaults) and
# surface bindings, applying each surface param's own default
# ("inputTex"/"none") exactly as the JS engine does.

sub _is_number {
    # Python excludes bool here; Perl true/false are the numbers 1/0, so
    # they pass (documented deviation, see module header).
    my ($value) = @_;
    return 0 if ref $value;
    # A string token (e.g. "1") must not pass as a number, even if it
    # looks like one: string-only scalars are rejected.
    my $sv = B::svref_2object(\$value);
    if (($sv->FLAGS & B::SVf_POK) && !($sv->FLAGS & B::SVf_IOK || $sv->FLAGS & B::SVf_NOK)) {
        return 0;
    }
    return Scalar::Util::looks_like_number($value) ? 1 : 0;
}

sub _is_string_value {
    # A JS string value: a plain string-only scalar. Dualvar booleans and
    # numbers do not count (compiler.js typeof value === 'string').
    my ($value) = @_;
    return 0 if ref $value || !defined $value;
    my $sv = B::svref_2object(\$value);
    return (($sv->FLAGS & B::SVf_POK) && !($sv->FLAGS & B::SVf_IOK || $sv->FLAGS & B::SVf_NOK)) ? 1 : 0;
}

sub _is_surface {
    my ($value) = @_;
    return ref $value eq 'HASH' && defined $value->{kind} && $value->{kind} eq 'surface' ? 1 : 0;
}

# Mirrors upstream std_enums.js oscKind (sine..noise2d; noise/noise1d alias kind 5,
# noise2d is the two-stage periodic noise).
my %_OSC_KINDS = (sine => 0, tri => 1, saw => 2, sawInv => 3, square => 4, noise => 5, noise1d => 5, noise2d => 6);
my @_OSC_PARAM_ORDER = ('type', 'min', 'max', 'speed', 'offset', 'seed');

# GAP-100: the standard enum tables osc() type paths may name (upstream
# std_enums.js channel/color/oscType/oscKind/midiMode/midiZone/audioBand).
# oscKind mirrors the port's %_OSC_KINDS above.
my %_STATIC_STD_ENUMS = (
    channel  => { r => 0, g => 1, b => 2, a => 3 },
    color    => { mono => 0, rgb => 1, hsv => 2 },
    oscType  => { sine => 0, linear => 1, sawtooth => 2, sawtoothInv => 3, square => 4, noise1d => 5, noise2d => 6 },
    oscKind  => { %_OSC_KINDS },
    midiMode => {
        noteChange => 0, gateNote => 1, gateVelocity => 2, triggerNote => 3, velocity => 4,
        cc => 5, cc14 => 6, nrpn => 7, pitchBend => 8, pressure => 9, polyPressure => 10,
    },
    midiZone => { lower => 0, upper => 1 },
    audioBand => { low => 0, mid => 1, high => 2, vol => 3, raw => 4 },
);

# GAP-100 sentinel for an osc() call the parser keeps as an ordinary effect
# call (no type keyword, no leading oscKind member, keywords that are not all
# oscillator fields): a parameter takes its default with S002 instead of
# evaluating the call's arguments (compiler.js OSC_EFFECT_CALL).
my $OSC_EFFECT_CALL = { kind => 'oscEffectCall' };
sub _is_osc_effect_call { ref $_[0] eq 'HASH' && $_[0] == $OSC_EFFECT_CALL }

# The compile scope is declared with the compiler below; the oscillator and
# argument helpers reference its diagnostics, effects catalog and pending
# chain accumulator (upstream's CompileScope fields).
our $_SCOPE;

# Mirrors upstream shaders/src/renderer/canvas.js sanitizeEnumName.
sub _sanitize_enum_name {
    my ($name) = @_;
    (my $result = $name) =~ s/\s+(.)/uc($1)/ge;
    $result =~ s/\s+//g;
    $result =~ s/[^A-Za-z0-9_]//g;
    return $result =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/ ? $result : undef;
}

# GAP-100 enum tables the compiler resolves osc() type member paths against:
# every effect parameter's choices plus the standard tables, with the palette
# entries lifted to the standard level (compiler.js enumsFor). Cached per
# catalog, invalidated when the catalog's effect count changes.
fieldhash my %_ENUM_TABLES;

sub _enums_for {
    my ($effects) = @_;
    my $count = scalar keys %$effects;
    my $cached = $_ENUM_TABLES{$effects};
    return $cached->{tables} if $cached && $cached->{count} == $count;

    my %registered;
    my %palette;
    my $palette_choices = $effects->{'filter/palette'}{params}{index}{choices};
    if (ref $palette_choices eq 'HASH') {
        for my $name (keys %$palette_choices) {
            my $val = $palette_choices->{$name};
            $palette{$name} = $val if $name !~ /:\z/ && defined $val;
        }
    }
    for my $effect_id (keys %$effects) {
        my $spec = $effects->{$effect_id};
        next unless ref $spec eq 'HASH';
        my ($namespace, $func) = $effect_id =~ /\A([^\/]+)\/(.+)\z/s or next;
        my $params = $spec->{params} or next;
        for my $param_name (keys %$params) {
            my $param = $params->{$param_name};
            next unless ref $param eq 'HASH';
            my $choices = $param->{choices};
            next unless ref $choices eq 'HASH';
            next if $param->{enum} || $param->{enumPath};
            my $table = $registered{$namespace}{$func}{$param_name} ||= {};
            for my $choice_name (keys %$choices) {
                my $val = $choices->{$choice_name};
                next if $choice_name =~ /:\z/ || !defined $val;
                $table->{$choice_name} = $val;
                my $sanitized = _sanitize_enum_name($choice_name);
                $table->{$sanitized} = $val if defined $sanitized && $sanitized ne $choice_name;
            }
        }
    }
    my %standard = (%_STATIC_STD_ENUMS, palette => \%palette);
    $_ENUM_TABLES{$effects} = { count => $count, tables => { registered => \%registered, standard => \%standard } };
    return $_ENUM_TABLES{$effects}{tables};
}

# GAP-100 member-path resolution against the enum tables (compiler.js
# resolveEnumPath): the first segment names a namespace table or a standard
# table, later segments descend; a miss anywhere yields undef.
sub _resolve_enum_path {
    my ($segments, $effects) = @_;
    return undef unless ref $segments eq 'ARRAY' && @$segments;
    my ($head, @rest) = @$segments;
    my $tables = _enums_for($effects);
    my $cur;
    if (exists $tables->{registered}{$head}) { $cur = $tables->{registered}{$head} }
    elsif (exists $tables->{standard}{$head}) { $cur = $tables->{standard}{$head} }
    else { return undef }
    for my $part (@rest) {
        if (ref $cur eq 'HASH' && exists $cur->{$part}) { $cur = $cur->{$part} }
        else { return undef }
    }
    return $cur;
}

# Upstream resolveAutomationEnum(node.oscType, 'oscKind', 0, 0..6, 'osc', 'type'):
# a number, an enum member path or a bare oscKind name gives the kind it names
# when that is one of 0 to 6. Anything else gives undef, and the caller falls
# back to 0 with S002.
sub _osc_type_of {
    my ($raw_type, $effects) = @_;
    my $kind;
    if (_is_number($raw_type)) {
        $kind = 0 + $raw_type;
    }
    elsif (_is_string_value($raw_type)) {
        if (index($raw_type, '.') >= 0) {
            $kind = _resolve_enum_path([split /\./, $raw_type], $effects);
        }
        else {
            $kind = exists $_OSC_KINDS{$raw_type} ? $_OSC_KINDS{$raw_type} : undef;
        }
    }
    return (defined $kind && looks_like_number($kind)
        && $kind == int($kind) && $kind >= 0 && $kind <= 6) ? 0 + $kind : undef;
}

# The name upstream's pushDiag appends to the S002 message (extractIdentifierName):
# an identifier or member path, or the literal's value, with `[Type]` when the
# value is falsy or the node has none. $meta carries the boolean provenance the
# port's boolean lowering would otherwise lose (see _evaluate_value).
sub _osc_type_label {
    my ($raw_type, $node, $meta) = @_;
    return 'osc' if _is_osc_effect_call($raw_type);
    if (defined $meta && exists $meta->{fromBool}) {
        return $meta->{fromBool} ? 'true' : '[Boolean]';
    }
    if (_is_string_value($raw_type)) { return "$raw_type" }
    if (_is_number($raw_type)) {
        if ($raw_type != 0 && $raw_type == $raw_type) {
            # JS String(number): Infinity spells out its name; Perl prints 'Inf'.
            return POSIX::isinf($raw_type) ? ($raw_type > 0 ? 'Infinity' : '-Infinity') : "$raw_type";
        }
        return '[Number]';
    }
    if (ref $node eq 'ARRAY' && $_HEX_COLORS{$node}) {
        my @values = @$node;
        push @values, 1 if @values == 3;
        return join(',', @values);
    }
    if (ref $raw_type eq 'ARRAY') {
        return (ref $node eq 'HASH' && ($node->{kind} // '') eq 'vector') ? "vec$node->{width}" : '[ArrayLiteral]';
    }
    if (is_automation_value($raw_type)) { return '[Oscillator]' }
    my $node_type = (ref $node eq 'HASH' && ($node->{kind} // '') eq 'Call')
        ? ({ osc => 'Oscillator', midi => 'Midi', audio => 'Audio' }->{ $node->{name} // '' } // 'unknown')
        : 'unknown';
    return "[$node_type]";
}

# GAP-100: upstream's parser keeps osc() an oscillator only when it has a
# `type:` keyword, an oscKind member as its first positional, no arguments at
# all, or keywords that are all oscillator fields. Any other osc() stays a
# call to an effect named `osc`, which a parameter gives its default with
# S002, without evaluating the call's arguments.
sub _is_oscillator_call {
    my ($call) = @_;
    my (@positional, @named);
    for my $arg (@{ $call->{args} }) {
        if (defined $arg->{name}) { push @named, $arg }
        else { push @positional, $arg }
    }
    my $first = @positional ? $positional[0]{value} : undef;
    return 1 if grep { ($_->{name} // '') eq 'type' } @named;
    return 1 if ref $first eq 'HASH' && ($first->{kind} // '') eq 'identifier'
        && index($first->{name} // '', 'oscKind.') == 0;
    return 1 if !@positional && !@named;
    return 1 if @named && !grep { my $kw = $_->{name} // ''; !grep { $_ eq $kw } @_OSC_PARAM_ORDER } @named;
    return 0;
}

# Compiles an `osc(...)` value-position call into the automation value shape the
# runtime evaluator consumes ({type: 'Oscillator', oscType, min, max, speed,
# offset, seed}), mirroring upstream's parser transformOscInvocation plus the
# validator's compileAutomationDescriptor: positional args fill
# type/min/max/speed/offset/seed in order, kwargs select by name, every field
# defaults as upstream defaults, min/max clamp into [0,1], nested osc() fields
# are allowed, positionals past the sixth slot are dropped and never
# evaluated, and the oscType resolves as upstream resolveAutomationEnum does
# (see _osc_type_of). Invalid programs throw DslError, as everywhere else in
# this compiler.
sub _compile_oscillator {
    my ($call, $bindings, $depth) = @_;
    my $loc = $call->{loc};
    if ($depth > MAX_AUTOMATION_DEPTH) {
        _throw("Automation nesting exceeds the maximum depth of " . MAX_AUTOMATION_DEPTH, $loc);
    }
    my %fields;
    my @positional;
    for my $arg (@{ $call->{args} }) {
        if (defined $arg->{name}) {
            unless (grep { $_ eq $arg->{name} } @_OSC_PARAM_ORDER) {
                _throw("osc() unknown parameter '$arg->{name}'; valid: " . join(', ', @_OSC_PARAM_ORDER), $loc);
            }
            $fields{ $arg->{name} } = $arg->{value};
        }
        else {
            push @positional, $arg->{value};
        }
    }
    # Positionals left after the six slots are filled bind to nothing and are
    # never evaluated, with no diagnostic (upstream transformOscInvocation).
    my $pos = 0;
    for my $param_name (@_OSC_PARAM_ORDER) {
        if (!exists $fields{$param_name} && $pos < scalar @positional) {
            $fields{$param_name} = $positional[ $pos++ ];
        }
    }

    my $meta = { fromString => 0 };
    my $raw_type = !exists $fields{type} ? 0 : _evaluate_value($fields{type}, $bindings, $depth + 1, $meta);
    if (_is_string_value($raw_type) && $meta->{fromString}) {
        my $base = 'String literal not allowed for osc() type';
        my $message = (length $raw_type && index($base, $raw_type) < 0) ? "$base: '$raw_type'" : $base;
        _throw($message, (ref $fields{type} eq 'HASH' && $fields{type}{loc}) ? $fields{type}{loc} : $loc, 'S001');
    }
    my $is_bool = exists $meta->{fromBool};
    my $osc_type = $is_bool ? undef : _osc_type_of($raw_type, $_SCOPE ? $_SCOPE->{effects} : undef);
    if (!defined $osc_type) {
        my $base = 'osc() type must resolve to a supported enum value';
        my $label = _osc_type_label($raw_type, _bound_expression($fields{type}, $bindings), $meta);
        my $message = (length $label && index($base, $label) < 0) ? "$base: '$label'" : $base;
        push @{ $_SCOPE->{diagnostics} }, {
            code     => 'S002',
            severity => 'warning',
            message  => $message,
        };
        $osc_type = 0;
    }

    my $number_field = sub {
        my ($node, $name, $fallback, $clamp) = @_;
        return $fallback unless defined $node;
        my $value = _evaluate_value($node, $bindings, $depth + 1);
        return $fallback if _is_unsupported_input($value);
        return $fallback unless defined $value;
        return $value if is_automation_value($value);
        return $value if !ref $value && _is_number($value) && is_finite_number($value);
        _throw("osc() $name must be a number or a nested osc()", $loc);
    };
    my $apply_field = sub {
        my ($node, $name, $fallback, $clamp) = @_;
        my $value = $number_field->($node, $name, $fallback, $clamp);
        return $value unless $clamp;
        return $value < 0 ? 0 : $value > 1 ? 1 : $value if !ref $value;
        return $value;
    };

    return {
        type    => 'Oscillator',
        oscType => $osc_type,
        min     => $apply_field->(exists $fields{min}    ? $fields{min}    : undef, 'min',    0, 1),
        max     => $apply_field->(exists $fields{max}    ? $fields{max}    : undef, 'max',    1, 1),
        speed   => $apply_field->(exists $fields{speed}  ? $fields{speed}  : undef, 'speed',  1, 0),
        offset  => $apply_field->(exists $fields{offset} ? $fields{offset} : undef, 'offset', 0, 0),
        seed    => $apply_field->(exists $fields{seed}   ? $fields{seed}   : undef, 'seed',   1, 0),
    };
}

sub _compile_automation_call {
    my ($call, $bindings, $depth) = @_;
    if (($call->{name} // '') ne 'osc') {
        warn "Warning: $call->{name}() is unsupported in CPU ports; real-time input is unavailable. Ignoring this unsupported input value.\n";
        return undef;
    }
    return _compile_oscillator($call, $bindings, $depth);
}

# GAP-046 compile scope (upstream's CompileScope): search/effects for nested
# inline chains, the chain-argument accumulator (pending is non-null only while
# a chain call's arguments resolve, exactly upstream's bindings.pending),
# diagnostics (GAP-100) and the hidden-surface counter. Dynamically scoped so
# every nested compile sees its enclosing chain's accumulator; declared above
# the oscillator helpers, which read its diagnostics and catalog.

sub _evaluate_value {
    my ($value, $bindings, $osc_depth, $meta) = @_;
    $osc_depth = 0 unless defined $osc_depth;
    if (ref $value eq 'ARRAY') {
        return [map { _evaluate_value($_, $bindings, $osc_depth) } @$value];
    }
    if (_is_boolean_literal($value)) {
        # A boolean literal lowers to 1/0 where a raw value is consumed
        # (effect args, let bindings, osc() number fields). $meta keeps the
        # boolean provenance the lowering erases, so the osc() type path can
        # report it exactly as compiler.js sees the JS boolean.
        if ($meta) { $meta->{fromBool} = ($value eq 'true') ? 1 : 0 }
        return 0 + $value;
    }
    if (!ref $value) {
        if (_is_string_value($value)) {
            $meta->{fromString} = 1 if $meta;
            return $value;
        }
        return $value;
    }
    return $value unless ref $value eq 'HASH';
    my $kind = defined $value->{kind} ? $value->{kind} : '';
    if ($kind eq 'surface') { return $value }
    if ($kind eq 'Call') {
        if (($value->{name} // '') eq 'osc' && !_is_oscillator_call($value)) {
            return $OSC_EFFECT_CALL;
        }
        if ($value->{name} =~ /\A(?:osc|midi|audio)\z/) { return _compile_automation_call($value, $bindings, $osc_depth) }
        _throw("Unsupported DSL value $kind \"$value->{name}\"", $value->{loc});
    }
    if ($kind eq 'identifier') {
        my $name = $value->{name};
        if (exists $bindings->{$name}) {
            my $binding = $bindings->{$name};
            _throw("Effect partial \"$name\" cannot be used as a value", $value->{loc})
                if $binding->{kind} eq 'partial';
            # Upstream `let y = noise` makes y an alias of the effect name.
            return $binding->{name} if $binding->{kind} eq 'alias';
            # A value binding resolves lazily at its first use. Statement
            # order lets reassign by name; a cycle reports the resolving
            # chain (compiler.js evaluateValue).
            $_RESOLVING //= [];
            if ($binding->{resolved}) {
                if ($meta) {
                    $meta->{fromString} = 1 if $binding->{fromString};
                    $meta->{fromBool} = $binding->{fromBool} if exists $binding->{fromBool};
                }
                return $binding->{value};
            }
            if (grep { $_ eq $name } @$_RESOLVING) {
                _throw('Automation cycle detected: ' . join(' -> ', @$_RESOLVING, $name), $value->{loc});
            }
            push @$_RESOLVING, $name;
            my $binding_meta = { fromString => 0 };
            my $evaluated = _evaluate_value($binding->{expr}, $bindings, $osc_depth, $binding_meta);
            pop @$_RESOLVING;
            $binding->{value} = $evaluated;
            $binding->{fromString} = $binding_meta->{fromString};
            $binding->{fromBool} = $binding_meta->{fromBool} if exists $binding_meta->{fromBool};
            $binding->{resolved} = 1;
            if ($meta) {
                $meta->{fromString} = 1 if $binding->{fromString};
                $meta->{fromBool} = $binding->{fromBool} if exists $binding->{fromBool};
            }
            return $evaluated;
        }
        if ($_PENDING_NAMES && $_PENDING_NAMES->{$name}) {
            _throw("Variable used before assignment: '$name'", $value->{loc});
        }
        return $name;
    }
    if ($kind eq 'vector') {
        my $components = [map { _evaluate_value($_, $bindings) } @{ $value->{values} }];
        my $width = $value->{width};
        if (@$components != $width || grep { !_is_number($_) } @$components) {
            _throw("vec$width requires $width numeric values", $value->{loc});
        }
        return $components;
    }
    if ($kind eq 'unary') {
        my $operand = _evaluate_value($value->{argument}, $bindings);
        _throw('Unary arithmetic requires a number', $value->{loc}) unless _is_number($operand);
        return $value->{operator} eq '-' ? -$operand : $operand;
    }
    if ($kind eq 'binary') {
        my $left  = _evaluate_value($value->{left},  $bindings);
        my $right = _evaluate_value($value->{right}, $bindings);
        _throw('Arithmetic requires numeric values', $value->{loc})
            unless _is_number($left) && _is_number($right);
        my $operator = $value->{operator};
        return $left + $right if $operator eq '+';
        return $left - $right if $operator eq '-';
        return $left * $right if $operator eq '*';
        # JS division: n/0 -> +-Inf, 0/0 -> NaN (Perl's / dies on zero divide).
        return fdiv($left, $right);
    }
    # A chain in an argument (`tex: solid(color: #f00)`) compiles to its own
    # chain that writes a hidden surface; the consuming step carries it in
    # inlineChains and the renderer runs it ahead of the step (GAP-046).
    if ($kind eq 'Chain' && defined $_SCOPE && defined $_SCOPE->{pending}) {
        return _compile_inline_chain($value, $bindings);
    }
    _throw("Unsupported DSL value $kind", $value->{loc});
}

# Upstream CompileScope.compileInlineChain: compile the chain with inline
# semantics (no write() terminator required), assign it the next hidden
# surface name, queue it onto the enclosing chain call's pending list, and
# resolve to a surface reference the consuming step binds.
sub _compile_inline_chain {
    my ($chain, $bindings) = @_;
    my $compiled = _compile_chain($chain, $bindings, $_SCOPE->{search}, $_SCOPE->{effects}, { inline => 1 });
    my $surface = 'inline:' . $_SCOPE->{inline_count}++;
    push @{ $_SCOPE->{pending} }, { surface => $surface, chain => $compiled };
    return { kind => 'surface', name => $surface, loc => $chain->{loc} };
}

# Follow value aliases without evaluating discarded expressions or inline chains.
sub _bound_expression {
    my ($value, $bindings) = @_;
    my %seen;
    while (ref $value eq 'HASH' && $value->{kind} eq 'identifier' && !$seen{ $value->{name} }++) {
        my $binding = $bindings->{ $value->{name} };
        last unless $binding && $binding->{kind} eq 'value';
        $value = $binding->{expr};
    }
    return $value;
}

sub _capture_hex_colors {
    my ($value, $bindings) = @_;
    if (ref $value eq 'HASH' && $value->{kind} eq 'Call') {
        my @args = map { { %$_, value => _capture_hex_colors($_->{value}, $bindings) } } @{ $value->{args} };
        return { %$value, args => \@args };
    }
    if (ref $value eq 'HASH' && $value->{kind} eq 'Chain') {
        my @calls = map { _capture_hex_colors($_, $bindings) } @{ $value->{calls} };
        return { %$value, calls => \@calls };
    }
    my $resolved = _bound_expression($value, $bindings);
    return ref $resolved eq 'ARRAY' && $_HEX_COLORS{$resolved} ? $resolved : $value;
}

sub _call_args_by_slot {
    my ($args) = @_;
    my (@positional, %named, @named_order);
    for my $arg (@$args) {
        if (defined $arg->{name}) {
            push @named_order, $arg->{name} unless exists $named{ $arg->{name} };
            $named{ $arg->{name} } = $arg;
        }
        else { push @positional, $arg }
    }
    return (\@positional, \%named, \@named_order);
}

sub _add_unique_ref {
    my ($refs, $ref) = @_;
    push @$refs, $ref unless grep { $_->{name} eq $ref->{name} } @$refs;
}

# Tracks the unbound identifiers that survive declaration-time substitution,
# mirroring upstream validator.js substitute(clone(v.expr), [v.name]) so
# partial and call lets refuse direct and indirect cycles at declaration time.
sub _collect_unbound_refs {
    my ($node, $bindings, $resolving, $options, $out) = @_;
    $out = [] unless defined $out;
    return $out unless ref $node eq 'HASH';
    my $kind = $node->{kind} // '';
    if ($kind eq 'identifier') {
        my $name = $node->{name};
        my ($index) = grep { $resolving->[$_] eq $name } 0 .. $#$resolving;
        if (defined $index) {
            if ($options->{throw_on_cycle}) {
                _throw('Automation cycle detected: '
                    . join(' -> ', @{$resolving}[ $index .. $#$resolving ], $name),
                    $node->{loc}, 'S001');
            }
            return $out;
        }
        my $bound = $bindings->{ $name };
        if ($bound) {
            my @next_resolving = (@$resolving, $name);
            for my $ref (@{ $bound->{unboundRefs} // [] }) {
                _collect_unbound_refs(
                    { kind => 'identifier', name => $ref->{name}, loc => $ref->{loc} },
                    $bindings, \@next_resolving, $options, $out);
            }
        }
        else {
            _add_unique_ref($out, { name => $name, loc => $node->{loc} });
        }
        return $out;
    }
    if ($kind eq 'Call') {
        my ($positional, $named, $named_order) = _call_args_by_slot($node->{args});
        for my $arg (@$positional) {
            _collect_unbound_refs($arg->{value}, $bindings, $resolving, $options, $out);
        }
        for my $name (@$named_order) {
            _collect_unbound_refs($named->{$name}{value}, $bindings, $resolving, $options, $out);
        }
        return $out;
    }
    if ($kind eq 'Chain') {
        for my $call (@{ $node->{calls} }) {
            _collect_unbound_refs($call, $bindings, $resolving, $options, $out);
        }
        return $out;
    }
    if ($kind eq 'vector') {
        for my $item (@{ $node->{values} }) {
            _collect_unbound_refs($item, $bindings, $resolving, $options, $out);
        }
        return $out;
    }
    if ($kind eq 'unary') {
        return _collect_unbound_refs($node->{argument}, $bindings, $resolving, $options, $out);
    }
    if ($kind eq 'binary') {
        _collect_unbound_refs($node->{left}, $bindings, $resolving, $options, $out);
        return _collect_unbound_refs($node->{right}, $bindings, $resolving, $options, $out);
    }
    return $out;
}

sub _resolve_ref_group {
    my ($group, $bindings, $resolving, $options) = @_;
    my $out = [];
    for my $ref (@$group) {
        _collect_unbound_refs(
            { kind => 'identifier', name => $ref->{name}, loc => $ref->{loc} },
            $bindings, $resolving, $options, $out);
    }
    return $out;
}

sub _flatten_partial_refs {
    my ($partial_args) = @_;
    my $refs = [];
    for my $group (@{ $partial_args->{positional} }) {
        _add_unique_ref($refs, $_) for @$group;
    }
    for my $name (@{ $partial_args->{named_order} }) {
        _add_unique_ref($refs, $_) for @{ $partial_args->{named}{$name} };
    }
    return $refs;
}

# Mirrors compiler.js resolveArgValue: only a `let`-bound value-binding
# identifier substitutes its non-finite Number value through the JSON form
# (null for Infinity/-Infinity/NaN, 0 for -0); every other node keeps the
# evaluated value, as does a finite non-negative-zero number.
sub _resolve_arg_value {
    my ($node, $bindings, $value) = @_;
    return $value if !defined $value || ref $value || !looks_like_number($value);
    return $value if is_finite_number($value) && !(POSIX::signbit($value) && $value == 0);
    return $value unless ref $node eq 'HASH' && ($node->{kind} // '') eq 'identifier';
    my $binding = $bindings->{ $node->{name} };
    return $value unless $binding && ($binding->{kind} // '') eq 'value';
    return 0 if POSIX::signbit($value) && $value == 0;
    return _json_null();
}

sub _resolve_args {
    my ($args, $bindings, $call, $spec) = @_;
    my $positional = 0;
    my @groups;
    my @resolved;
    my $diagnostics = $_SCOPE->{diagnostics};
    for my $arg (@$args) {
        my $start = scalar @$diagnostics;
        # Positionals bind left to right over the definition's parameter names;
        # keywords carry their own name (compiler.js resolveArgs). The cursor
        # advances past the definition's end, where the written name is undef.
        my $written = defined $arg->{name}
            ? $arg->{name}
            : ($spec ? $spec->{paramOrder}[ $positional++ ] : undef);
        my $name = ($spec && $spec->{paramAliases} && defined $written
                && exists $spec->{paramAliases}{$written})
            ? $spec->{paramAliases}{$written} : $written;
        my $expr = _bound_expression($arg->{value}, $bindings);
        if ($spec && ref $expr eq 'HASH' && $expr->{kind} eq 'Chain'
            && grep { $_->{kind} ne 'Call' || $_->{name} eq 'read' || $_->{name} eq 'read3d' } @{ $expr->{calls} }) {
            _throw("Chain for argument '$name' in $call->{name}() may contain only effect calls", $expr->{loc}, 'S001');
        }
        my $resolved = _resolve_arg_value($arg->{value}, $bindings, _evaluate_value($arg->{value}, $bindings));
        # GAP-100: a non-oscillator osc() call in a parameter position takes the
        # parameter's declared default per its type (compiler.js resolveArgs).
        my $param = ($spec && defined $name && exists $spec->{params}{$name})
            ? $spec->{params}{$name} : undef;
        if ($param && _is_osc_effect_call($resolved)) {
            my $type = defined $param->{type} ? $param->{type} : '';
            if ($type eq 'string') {
                my $loc = (ref $arg->{value} eq 'HASH' && $arg->{value}{loc})
                    ? $arg->{value}{loc}
                    : (defined $arg->{loc} ? $arg->{loc} : $call->{loc});
                _throw("String parameter '$name' requires a quoted string literal, got Call", $loc, 'S001');
            }
            elsif ($type eq 'bool' || $type eq 'boolean') {
                push @$diagnostics, {
                    code     => 'S002',
                    severity => 'warning',
                    message  => "Argument out of range for '$name' in $call->{name}()",
                };
                $resolved = exists $param->{default} ? _js_boolean($param->{default}) : 0;
            }
            elsif ($type eq 'member' || $type eq 'enum') {
                $resolved = $param->{default} if exists $param->{default};
            }
            elsif (exists $param->{default}
                && grep { $_ eq $type } ('float', 'int', 'palette', 'color', 'vec4', 'vec3', 'vec2', 'mat3')) {
                push @$diagnostics, {
                    code     => 'S002',
                    severity => 'warning',
                    message  => "Argument out of range for '$name' in $call->{name}()",
                };
                $resolved = $param->{default};
            }
        }
        # Diagnostics follow the parameter's definition order regardless of the
        # call's argument order: group per argument, sort by the parameter's
        # index (JS Array.sort is stable, so ties keep argument order).
        push @groups, {
            index   => $spec ? _param_order_index($spec->{paramOrder}, $name) : 0,
            seq     => scalar @groups,
            entries => [ splice(@$diagnostics, $start) ],
        };
        push @resolved, { %$arg, value => $resolved };
    }
    for my $group (sort { $a->{index} <=> $b->{index} || $a->{seq} <=> $b->{seq} } @groups) {
        push @$diagnostics, @{ $group->{entries} };
    }
    return \@resolved;
}

# JS Array.prototype.indexOf over the definition's parameter names: the first
# matching entry's index, or -1 (also for an undefined name).
sub _param_order_index {
    my ($names, $name) = @_;
    return -1 unless defined $name;
    for my $i (0 .. $#$names) {
        return $i if defined $names->[$i] && $names->[$i] eq $name;
    }
    return -1;
}

sub _js_boolean {
    my ($value) = @_;
    return 0 if !defined $value;
    return (0 + $value) ? 1 : 0 if ref $value eq 'JSON::PP::Boolean';
    return 1 if ref $value;
    return (length $value && $value ne '0' && $value == $value) ? 1 : 0;
}

sub _merge_args {
    my ($stored, $call) = @_;
    return { %$call, name => $stored->{name} } unless $stored->{argMode};
    return { %$stored, loc => $call->{loc} } unless $call->{argMode};
    my @args = (@{ $stored->{args} }, @{ $call->{args} });
    if ($stored->{argMode} eq 'positional' && $call->{argMode} eq 'positional') {
        return { %$call, name => $stored->{name}, args => \@args };
    }

    my (@positional, %named, @order);
    for my $arg (@args) {
        my $name = $arg->{name};
        if (defined $name) {
            push @order, $name unless exists $named{$name};
            $named{$name} = $arg;
        }
        else { push @positional, $arg }
    }
    # A partial or call written mixed keeps the mixed mode, so the call binds
    # positionals to unclaimed slots instead of by index (compiler.js
    # mergeArgs); non-mixed merges keep index binding.
    my $written_mixed = (($stored->{argMode} // '') eq 'mixed') || (($call->{argMode} // '') eq 'mixed');
    my $merged = { %$call, name => $stored->{name}, args => [@positional, @named{@order}],
                   argMode => @positional ? ($written_mixed ? 'mixed' : 'merged') : 'named' };
    if (!$written_mixed && @positional && grep { defined $_->{name} && $_->{name} !~ /\A_(?:id|skip)\z/ } @{ $stored->{args} }) {
        $merged->{colorSplatLimit} = $stored->{colorSplatLimit} // scalar grep { !defined $_->{name} } @{ $stored->{args} };
    }
    return $merged;
}

sub _merge_partial {
    my ($stored, $call) = @_;
    my $merged = _merge_args($stored, $call);
    my $namespace = $call->{namespace} // $stored->{namespace};
    $merged->{namespace} = $namespace if defined $namespace;
    return $merged;
}

sub _effect_arguments {
    my ($call, $spec, $bindings) = @_;
    my $names = $spec->{paramOrder};
    # GAP-065: a mixed call binds keywords to their own slots and positionals
    # to the remaining unclaimed slots left to right (compiler.js
    # effectArguments). Excess positionals warn and are discarded before their
    # values are evaluated or inline chains compiled; unknown keywords bind no
    # slot and are refused later by the parameter check.
    if (($call->{argMode} // '') eq 'mixed') {
        my @positional = grep { !defined $_->{name} } @{ $call->{args} };
        my @named = grep { defined $_->{name} } @{ $call->{args} };
        my $aliases = $spec->{paramAliases} // {};
        my (%named_by, @extra_named);
        my %param_set = map { $_ => 1 } @$names;
        for my $arg (@named) {
            my $canonical = exists $aliases->{ $arg->{name} } ? $aliases->{ $arg->{name} } : $arg->{name};
            if (!$param_set{$canonical}) {
                push @extra_named, $arg;
                next;
            }
            push @{ $named_by{$canonical} }, $arg;
        }
        my @bound;
        my $pos = 0;
        my ($splat_values, $splat_arg);
        for my $i (0 .. $#$names) {
            my $param_name = $names->[$i];
            my $from_keyword = exists $named_by{$param_name};
            if ($pos < scalar @positional && $param_name eq 'r'
                && ($spec->{params}{r}{type} // '') ne 'color'
                && $names->[$i + 1] eq 'g' && $names->[$i + 2] eq 'b') {
                my $color = _bound_expression($positional[$pos]{value}, $bindings);
                if (ref $color eq 'ARRAY' && $_HEX_COLORS{$color}) {
                    $splat_arg = $positional[ $pos++ ];
                    $splat_values = { r => $color->[0], g => $color->[1], b => $color->[2] };
                }
            }
            if ($from_keyword) {
                push @bound, @{ $named_by{$param_name} };
            }
            elsif ($splat_values && exists $splat_values->{$param_name}) {
                push @bound, { %$splat_arg, name => $param_name, value => $splat_values->{$param_name} };
            }
            elsif ($pos < scalar @positional) {
                push @bound, { %{ $positional[ $pos++ ] }, name => $param_name };
            }
        }
        if ($pos < scalar @positional) {
            warn "Too many positional arguments for $call->{name}(): '$call->{name}' takes " . scalar(@$names) . "\n";
        }
        push @bound, @extra_named;
        return \@bound;
    }
    my @positional = grep { !defined $_->{name} } @{ $call->{args} };
    my @named = grep { defined $_->{name} } @{ $call->{args} };
    if (@positional > @$names) {
        warn "Too many positional arguments for $call->{name}(): '$call->{name}' takes " . scalar(@$names) . "\n";
        splice @positional, scalar @$names;
    }

    # Hex at a scalar r/g/b triple supplies its three indexed channels. Any
    # subsequent positionals keep their original parameter index.
    for my $r (0 .. $#positional) {
        next unless $names->[$r] eq 'r';
        last if $r >= ($call->{colorSplatLimit} // scalar @$names) || $r + 2 >= @$names
            || $names->[$r + 1] ne 'g' || $names->[$r + 2] ne 'b' || $spec->{params}{r}{type} eq 'color';
        my $arg = $positional[$r];
        my $color = _bound_expression($arg->{value}, $bindings);
        if (ref $color eq 'ARRAY' && $_HEX_COLORS{$color}) {
            splice @positional, $r, 3, map { { %$arg, value => $_ } } @$color[0..2];
        }
        last;
    }
    return [@positional, @named] unless ($call->{argMode} // '') eq 'merged';

    my $aliases = $spec->{paramAliases} // {};
    my %overridden = map { ($aliases->{$_->{name}} // $_->{name}) => 1 } @named;
    my @indexed;
    for my $index (0 .. $#positional) {
        my $name = $names->[$index];
        push @indexed, { %{ $positional[$index] }, name => $name } unless $overridden{$name};
    }
    return [@indexed, @named];
}

sub _resolve_effect {
    my ($func, $search, $effects) = @_;
    for my $namespace (@$search) {
        my $effect_id = "$namespace/$func";
        return $effect_id if exists $effects->{$effect_id};
    }
    return undef;
}

# Lower a surface argument (or a param's own default) to an evaluator
# binding: undef means leave unbound (a blank 1x1, matching JS emptySurface),
# '@current' binds the chain's current image, ['surface', 'oN'] a named
# surface.
sub _surface_marker {
    my ($value, $name, $loc) = @_;
    return undef if !defined $value || (!ref $value && $value eq 'none');
    return '@current' if !ref $value && $value eq 'inputTex';
    return ['surface', $value->{name}] if _is_surface($value);
    _throw("Parameter \"$name\" must be a surface reference", $loc);
}

# Map a call's arguments onto the effect's params, splitting value params
# (handed to render_effect) from surface bindings. Value validation happens
# in the renderer before coercion; unknown parameter names are rejected here.
# Catalog slider ranges remain UI hints. paramOrder stands in for
# Python's list(param_specs.keys()) (see module header).
# Hard removal date for every deprecated parameter alias, mirroring upstream's
# ALIAS_EOL_DATE (shaders/src/lang/paramAliases.js).
my $ALIAS_EOL_DATE = '2027-06-01';

sub _normalize_effect {
    my ($effect_id, $spec, $args, $loc) = @_;
    my $param_specs = $spec->{params};
    my $param_names = $spec->{paramOrder};
    my $aliases = $spec->{paramAliases};
    my $named = (@$args && defined $args->[0]{name}) ? 1 : 0;
    my (%params, %surfaces, %provided, %canonical_supplied, %alias_warned);
    if ($named) {
        for my $arg (@$args) {
            next if !defined $arg->{name} || _is_unsupported_input($arg->{value});
            $canonical_supplied{ $arg->{name} } = 1;
        }
    }
    for my $index (0 .. $#$args) {
        my $arg = $args->[$index];
        my $supplied =
              $named                 ? $arg->{name}
            : $index < @$param_names ? $param_names->[$index]
            :                          undef;
        # Deprecated aliases resolve exactly as upstream's resolveParamAliases:
        # an alias present without its canonical name migrates the value; with
        # both present the canonical name wins; the alias is always consumed.
        # Only named arguments participate, matching upstream's kwarg-only
        # resolution.
        my $name = ($named && $aliases && defined $aliases->{$supplied})
            ? $aliases->{$supplied} : $supplied;
        if (!defined $name || $name eq '' || !exists $param_specs->{$name}) {
            my $bad = (defined $supplied && $supplied ne '') ? $supplied : 'argument ' . ($index + 1);
            _throw("Unknown parameter \"$bad\" for $effect_id; accepted: " . join(', ', @$param_names),
                $arg->{loc});
        }
        next if _is_unsupported_input($arg->{value});
        if ($named && $supplied ne $name) {
            warn "param '$supplied' is deprecated, use '$name' instead. Aliases will be removed on $ALIAS_EOL_DATE.\n"
                unless $alias_warned{$supplied};
            $alias_warned{$supplied} = 1;
            next if $canonical_supplied{$name};
        }
        $provided{$name} = 1;
        my $pspec = $param_specs->{$name};
        if (ref $pspec eq 'HASH' && defined $pspec->{type} && $pspec->{type} eq 'surface') {
            my $marker = _surface_marker($arg->{value}, $name, $arg->{loc});
            $surfaces{$name} = $marker if defined $marker;
        }
        else {
            $params{$name} = $arg->{value};
        }
    }
    for my $name (@$param_names) {
        my $pspec = $param_specs->{$name};
        if (ref $params{$name} eq 'ARRAY' && ref $pspec eq 'HASH') {
            _throw("Parameter \"$name\" must be a finite number", $loc) if $pspec->{type} eq 'float';
            _throw("Parameter \"$name\" must be an integer", $loc) if $pspec->{type} eq 'int';
        }
        # GAP-038: a constant scalar argument matches the reference's
        # normalizeValue (src/effects/definition.js): a float parameter rejects
        # a non-finite Number and an int parameter rejects a non-integer
        # Number (Infinity and NaN included), both at compile with the call's
        # location. Bool, member and palette parameters keep passing
        # non-finite Numbers through (GAP-097), and the JSON-cloned null of a
        # let-bound non-finite stays a render-time rejection. Vectors keep
        # their own rejection above.
        if (ref $pspec eq 'HASH' && defined $pspec->{type} && exists $params{$name}
            && !ref $params{$name} && _is_number($params{$name})) {
            my $value = $params{$name};
            _throw("Parameter \"$name\" must be a finite number", $loc)
                if $pspec->{type} eq 'float' && !is_finite_number($value);
            _throw("Parameter \"$name\" must be an integer", $loc)
                if $pspec->{type} eq 'int'
                    && (!is_finite_number($value) || $value != int($value));
        }
        next unless ref $pspec eq 'HASH' && defined $pspec->{type} && $pspec->{type} eq 'surface';
        next if $provided{$name} || !exists $pspec->{default};
        my $marker = _surface_marker($pspec->{default}, $name, undef);
        $surfaces{$name} = $marker if defined $marker;
    }
    return (\%params, \%surfaces);
}

sub _volume_references {
    my ($call) = @_;
    return undef if ($call->{argMode} // '') ne 'positional' || @{ $call->{args} } != 2;
    my @names;
    for my $arg (@{ $call->{args} }) {
        my $value = $arg->{value};
        if (ref $value eq 'HASH' && $value->{kind} eq 'surface') {
            push @names, $value->{name};
        }
        elsif (ref $value eq 'HASH' && ($value->{kind} // '') eq 'identifier' && index($value->{name}, '.') < 0) {
            push @names, $value->{name};
        }
        else {
            return undef;
        }
    }
    return \@names;
}

sub _read3d_references {
    my ($call) = @_;
    return _volume_references($call) if ($call->{argMode} // '') ne 'named';
    my %named = map { $_->{name} => $_ } @{ $call->{args} };
    return undef unless exists $named{tex3d} && exists $named{geo};
    return _volume_references({
        argMode => 'positional',
        args    => [ $named{tex3d}, $named{geo} ],
    });
}

sub _compile_chain {
    my ($chain, $bindings, $search, $effects, $opts) = @_;
    $opts = {} unless ref $opts eq 'HASH';
    my @steps;
    my $has_input             = 0;
    my $has_image             = 0;
    my $has_volume            = 0;
    my $starts_with_generator = 0;
    my $open_loop;
    # A subchain block contributes its body calls in place. Upstream's validator
    # wraps them in `_subchain_begin`/`_subchain_end` markers, which its expander
    # passes through without a render pass; the body's calls take the subchain's
    # position and the following calls shift, as upstream's flatMap does.
    my $calls = [map { $_->{kind} eq 'Subchain' ? @{ $_->{body} } : $_ } @{ $chain->{calls} }];
    for my $index (0 .. $#$calls) {
        my $call = $calls->[$index];
        my $binding = $bindings->{ $call->{name} };
        if (defined $binding) {
            if ($binding->{kind} eq 'alias') {
                # Upstream `let x = noise` makes `x` an alias of the effect
                # function; the call takes the aliased name (compiler.js).
                $call = { %$call, name => $binding->{name} };
            }
            else {
                _throw("Binding \"$call->{name}\" is not callable", $call->{loc})
                    unless $binding->{kind} eq 'partial';
                $call = _merge_partial($binding->{call}, $call);
            }
        }
        my $read = $call->{name} eq 'read' || $call->{name} eq 'read3d';
        my (%metadata, @parameters);
        for my $arg (@{ $call->{args} }) {
            my $name = $arg->{name} // '';
            if ($name eq '_id') {
                delete $metadata{_id};
                my $id = $arg->{value};
                $metadata{_id} = $id if !ref $id && !_is_boolean_literal($id)
                    && $id =~ /\A[A-Za-z][A-Za-z0-9_]*\z/ && !_is_number($id);
                next;
            }
            if ($name eq '_skip') {
                my $keyword = _is_boolean_literal($arg->{value});
                if ($read) {
                    delete $metadata{_skip};
                    $metadata{_skip} = JSON::PP::true if $keyword && $arg->{value} eq 'true';
                    next;
                }
                next if $keyword && $arg->{value} eq 'false';
            }
            push @parameters, $arg;
        }
        $call = { %$call, args => \@parameters };
        my $namespaces = $call->{namespace} ? [ $call->{namespace} ] : $search;
        my $effect_id = _resolve_effect($call->{name}, $namespaces, $effects);
        my $spec = defined $effect_id ? $effects->{$effect_id} : undef;
        my $raw = $spec ? _effect_arguments($call, $spec, $bindings) : \@parameters;
        # Chain arguments compile while this call's arguments resolve; they
        # belong to this call (upstream swaps bindings.pending around
        # resolveArgs and restores it in a finally).
        my $args;
        my $inline_chains;
        {
            local $_SCOPE->{pending} = [];
            $args = _resolve_args($raw, $bindings, $call, $spec);
            $inline_chains = $_SCOPE->{pending};
        }
        if ($call->{name} eq 'read') {
            if ($index != 0 || @$args != 1 || !_is_surface($args->[0]{value})) {
                _throw('read(surface) must begin a chain', $call->{loc});
            }
            push @steps, { %metadata, kind => 'read', surface => $args->[0]{value}{name}, loc => $call->{loc} };
            $has_input = 1;
            $has_image = 1;
            next;
        }
        if ($call->{name} eq 'write') {
            _throw('loopBegin must be closed by loopEnd before write', $call->{loc}) if $open_loop;
            if (!$has_image || @$args != 1 || !_is_surface($args->[0]{value})) {
                _throw('write(surface) requires a current image', $call->{loc});
            }
            push @steps, { %metadata, kind => 'write', surface => $args->[0]{value}{name}, loc => $call->{loc} };
            next;
        }
        # Built-in volume I/O (upstream `_write3d` and `_read3d`). write3d stores the
        # current volume and geometry under the two names and passes the chain through;
        # read3d starts a chain from them. A mid-chain read3d() is not a starter, so it
        # fails below as an unknown effect, as a one-argument read3d() at a chain start
        # does.
        if ($call->{name} eq 'write3d') {
            # Upstream's lexer reserves write3d, so it cannot start a chain.
            _throw('Expected effect or IO function name', $call->{loc}) if $index == 0;
            _throw('loopBegin must be closed by loopEnd before write', $call->{loc}) if $open_loop;
            my $references = _volume_references($call);
            _throw('Expected surface reference', $call->{loc}) unless $references;
            push @steps, {
                %metadata,
                kind     => 'write3d',
                volume   => $references->[0],
                geometry => $references->[1],
                loc      => $call->{loc},
            };
            next;
        }
        if ($index == 0 && $call->{name} eq 'read3d' && (my $references = _read3d_references($call))) {
            push @steps, {
                %metadata,
                kind     => 'read3d',
                volume   => $references->[0],
                geometry => $references->[1],
                loc      => $call->{loc},
            };
            $has_input = 1;
            $has_volume = 1;
            next;
        }
        if (!defined $effect_id) {
            _throw("Unknown effect \"$call->{name}\" in search namespaces " . join(', ', @$namespaces),
                $call->{loc});
        }
        my $domain = $spec->{domain} || 'image';
        if ($domain eq 'volume-generator') {
            if ($index != 0 && !($spec->{iterated} && $has_volume)) {
                _throw("Generator $effect_id must begin a chain", $call->{loc});
            }
            $starts_with_generator = 1 if $index == 0;
            $has_input  = 1;
            $has_volume = 1;
        }
        elsif ($domain eq 'volume-filter') {
            _throw("volume filter $effect_id requires a volume input", $call->{loc}) unless $has_volume;
            $has_input = 1;
        }
        elsif ($domain eq 'volume-renderer') {
            _throw("volume renderer $effect_id requires a volume input", $call->{loc}) unless $has_volume;
            $has_input = 1;
            $has_image = 1;
        }
        elsif ($domain eq 'loop-begin') {
            _throw("$effect_id requires a current image", $call->{loc}) unless $has_image;
            _throw('nested loopBegin regions are not supported', $call->{loc}) if $open_loop;
            $open_loop = $call->{loc};
        }
        elsif ($domain eq 'loop-end') {
            _throw('loopEnd has no matching loopBegin', $call->{loc}) unless $open_loop;
            _throw("$effect_id requires a current image", $call->{loc}) unless $has_image;
            $open_loop = undef;
        }
        elsif ($spec->{kind} eq 'generator') {
            _throw("Generator $effect_id must begin a chain", $call->{loc}) if $index != 0;
            $starts_with_generator = 1;
            $has_input             = 1;
            $has_image             = 1;
        }
        elsif (!$has_image) {
            my $requires_input_tex = 0;
            for my $p (@{ $spec->{passes} }) {
                my @sources = values %{ $p->{inputs} || {} };
                $requires_input_tex = 1, last if grep { defined $_ && $_ eq 'inputTex' } @sources;
            }
            if ($requires_input_tex) {
                _throw("$spec->{kind} $effect_id requires an input; begin with a generator or read(oN)",
                    $call->{loc});
            }
            $has_input = 1;
            $has_image = 1;
        }
        my ($params, $surfaces) = _normalize_effect($effect_id, $spec, $args, $call->{loc});
        my %step = (
            %metadata,
            kind      => 'effect',
            effect_id => $effect_id,
            params    => $params,
            surfaces  => $surfaces,
            loc       => $call->{loc},
            # The renderer validates these params with the DSL compiler's
            # allowNonFiniteNumber allowance (bool/member/palette).
            dsl       => 1,
        );
        $step{inline_chains} = $inline_chains if @$inline_chains;
        push @steps, \%step;
    }
    _throw('loopBegin must be closed by loopEnd before the chain ends', $open_loop) if $open_loop;
    if (!$opts->{inline}
        && $starts_with_generator
        && (!@steps || ($steps[-1]{kind} ne 'write' && $steps[-1]{kind} ne 'write3d'))) {
        _throw('Generator chain must end with write(oN)', $chain->{loc});
    }
    return { steps => \@steps, loc => $chain->{loc} };
}

sub compile_dsl {
    my ($source, $effects, $options) = @_;
    $options = {} unless defined $options;
    my $ast = parse_dsl($source, $options);
    _throw('Missing required search directive', $ast->{loc}) if !@{ $ast->{search} };

    # Statement-order lets: each chain sees only the lets declared at or
    # before its own index (upstream compiler.js declareThrough); a later let
    # of the same name reassigns it for later statements only. Value bindings
    # resolve lazily at first use; partials keep their call unresolved and
    # merge their arguments where they are called. One compile scope per
    # program (upstream's CompileScope).
    local $_SCOPE = { search => $ast->{search}, effects => $effects, pending => undef, inline_count => 0,
                      diagnostics => [] };

    my %bindings;
    my @all_bindings = @{ $ast->{bindings} };
    my $next_binding = 0;
    $_RESOLVING = [];

    # Upstream `let x = noise` makes `x` an alias of the effect function, and
    # `let y = x` copies a partial or an alias (compiler.js aliasBinding).
    my $alias_binding = sub {
        my ($expr) = @_;
        return undef unless ref $expr eq 'HASH'
            && ($expr->{kind} // '') eq 'identifier'
            && index($expr->{name}, '.') < 0;
        my $bound = $bindings{ $expr->{name} };
        if (defined $bound) {
            return ($bound->{kind} eq 'partial' || $bound->{kind} eq 'alias') ? $bound : undef;
        }
        return defined _resolve_effect($expr->{name}, $ast->{search}, $effects)
            ? { kind => 'alias', name => $expr->{name} } : undef;
    };

    my $declare_binding = sub {
        my ($binding) = @_;
        my $value = $binding->{value};
        if (ref $value eq 'HASH' && ($value->{kind} // '') eq 'Call'
            && $value->{name} !~ /\A(?:osc|midi|audio)\z/) {
            my ($positional, $named, $named_order) = _call_args_by_slot($value->{args});
            my $resolving = [ $binding->{name} ];
            my $options = { throw_on_cycle => 1 };
            my @own_positional = map {
                _collect_unbound_refs($_->{value}, \%bindings, $resolving, $options)
            } @$positional;
            my %own_named = map {
                $_ => _collect_unbound_refs($named->{$_}{value}, \%bindings, $resolving, $options)
            } @$named_order;
            my $call = _capture_hex_colors($value, \%bindings);
            my $previous = $bindings{ $call->{name} };
            my $partial_args = {
                positional  => \@own_positional,
                named       => \%own_named,
                named_order => [ @$named_order ],
            };
            if ($previous && $previous->{kind} eq 'partial') {
                $call = _merge_partial($previous->{call}, $call);
                # Other partial arguments keep their existing use-site resolution.
                my $prev_args = $previous->{partialArgs};
                my %merged_named = (%{ $prev_args->{named} }, %own_named);
                my @merged_order = (
                    @{ $prev_args->{named_order} },
                    (grep { !exists $prev_args->{named}{$_} } @$named_order),
                );
                $partial_args = {
                    positional  => [ @{ $prev_args->{positional} }, @own_positional ],
                    named       => \%merged_named,
                    named_order => \@merged_order,
                };
            }
            elsif ($previous && $previous->{kind} eq 'alias') {
                $call = { %$call, name => $previous->{name} };
            }
            $bindings{ $binding->{name} } = {
                kind => 'partial', call => $call, partialArgs => $partial_args,
                unboundRefs => _flatten_partial_refs($partial_args),
            };
            return;
        }
        if (my $alias = $alias_binding->($value)) {
            if (($alias->{kind} // '') eq 'partial') {
                my $resolving = [ $binding->{name}, $value->{name} ];
                my $options = { throw_on_cycle => 1 };
                my %resolved_named = map {
                    $_ => _resolve_ref_group($alias->{partialArgs}{named}{$_}, \%bindings, $resolving, $options)
                } @{ $alias->{partialArgs}{named_order} };
                my $partial_args = {
                    positional  => [ map {
                        _resolve_ref_group($_, \%bindings, $resolving, $options)
                    } @{ $alias->{partialArgs}{positional} } ],
                    named       => \%resolved_named,
                    named_order => [ @{ $alias->{partialArgs}{named_order} } ],
                };
                $bindings{ $binding->{name} } = {
                    %$alias, partialArgs => $partial_args,
                    unboundRefs => _flatten_partial_refs($partial_args),
                };
                return;
            }
            $bindings{ $binding->{name} } = $alias;
            return;
        }
        # A bare identifier value must name something resolvable now (an
        # earlier binding, an alias, or an effect), as declareVar requires.
        if (ref $value eq 'HASH' && ($value->{kind} // '') eq 'identifier'
            && index($value->{name}, '.') < 0
            && !exists $bindings{ $value->{name} }
            && !defined _resolve_effect($value->{name}, $ast->{search}, $effects)) {
            _throw("Variable used before assignment: '$value->{name}'", $value->{loc});
        }
        my $unbound_refs = _collect_unbound_refs($value, \%bindings, [ $binding->{name} ], { throw_on_cycle => 0 });
        $bindings{ $binding->{name} } = {
            kind => 'value', expr => _capture_hex_colors($value, \%bindings),
            resolved => 0, value => undef, unboundRefs => $unbound_refs,
        };
    };

    my $declare_through = sub {
        my ($chain_index) = @_;
        while ($next_binding <= $#all_bindings
               && ($all_bindings[$next_binding]{planIndex} // 0) <= $chain_index) {
            $declare_binding->($all_bindings[$next_binding++]);
        }
    };

    my @chains;
    for my $chain_index (0 .. $#{ $ast->{chains} }) {
        $declare_through->($chain_index);
        $_PENDING_NAMES = { map { $_->{name} => 1 } @all_bindings[ $next_binding .. $#all_bindings ] };
        push @chains, _compile_chain($ast->{chains}[$chain_index], \%bindings, $ast->{search}, $effects);
    }
    $_PENDING_NAMES = undef;
    $declare_through->(1e9);
    $_RESOLVING = undef;

    my $last_written;
    for my $chain (@chains) {
        for my $step (@{ $chain->{steps} }) {
            $last_written = $step->{surface} if $step->{kind} eq 'write';
        }
    }
    my $render_surface = $ast->{render} ? $ast->{render}{name} : $last_written;
    if (!defined $render_surface) {
        _throw('No render surface specified and no write() found - add render(oN) or write(oN)', $ast->{loc});
    }

    return {
        search         => [@{ $ast->{search} }],
        chains         => \@chains,
        render_surface => $render_surface,
        # GAP-100: the compile's S002 diagnostics in their final sorted order
        # (compiler.js returns the same array on the frozen plan).
        diagnostics    => [@{ $_SCOPE->{diagnostics} }],
    };
}

# ---- diagnostic error object ----

package Math::Fractal::Noisemaker::DSL::Error;

# Exception object thrown by every tokenizer/parser/compiler diagnostic —
# port of dsl/error.py DslError (a SyntaxError subclass in Python).
# Stringifies as "<sourceName>:<line>:<column>: <message>\n" so an uncaught
# die prints the located diagnostic like the Python SyntaxError text.

use overload
    '""'     => sub { $_[0]->{message} },
    fallback => 1;

sub new {
    my ($class, $message, $location, $code) = @_;
    $location = {} unless ref $location eq 'HASH';
    my $source_name = defined $location->{sourceName} ? $location->{sourceName} : '<dsl>';
    my $line        = defined $location->{line}       ? $location->{line}       : 1;
    my $column      = defined $location->{column}     ? $location->{column}     : 1;
    return bless {
        (defined $code ? (code => $code) : ()),
        message     => "$source_name:$line:$column: $message\n",
        source_name => $source_name,
        line        => $line,
        column      => $column,
    }, $class;
}

sub throw { my $class = shift; die $class->new(@_) }

sub message     { $_[0]{message} }
sub source_name { $_[0]{source_name} }
sub line        { $_[0]{line} }
sub column      { $_[0]{column} }
sub code        { $_[0]{code} }

1;

__END__

=head1 NAME

Math::Fractal::Noisemaker::DSL - parse and compile Polymorphic compositions

=head1 SYNOPSIS

    use Math::Fractal::Noisemaker::DSL qw(compile_dsl);
    use Math::Fractal::Noisemaker::Renderer qw(meta);
    my $plan = compile_dsl(
        "search synth, filter\nnoise(seed: 3).invert().write(o0)\nrender(o0)",
        meta()->{effects},
        {sourceName => 'example.dsl'},
    );

=head1 FUNCTIONS

C<tokenize_dsl>, C<parse_dsl>, and C<compile_dsl> are optional exports.

=head2 tokenize_dsl($source, $options)

Returns an array reference of tokens with type, lexeme, value, and source
location fields. C<$options> is an optional hash with C<sourceName> for errors.

=head2 parse_dsl($source, $options)

Returns the parsed syntax tree. Accepts the same source and options as the
tokenizer. Token and syntax-tree internals may change; most callers should
use C<compile_dsl> or C<Renderer::render_dsl>.

=head2 compile_dsl($source, $effects, $options)

C<$effects> is the catalog's C<effects> hash. Returns a plan containing
C<search> (namespace array), C<chains> (compiled chains), and C<render_surface>
(output name). Compilation checks names, arguments, and chain domains;
effect parameter values are validated when the renderer runs the plan.
Compilation neither executes kernels nor performs network I/O.

=head1 LANGUAGE

C<search synth, filter> selects effect namespaces. Dotted calls compose
effects; keyword arguments use C<name: value>. C<write(o0)> stores an image;
C<read(o0)> begins a chain from a previously written or seeded image.
C<render(o0)> selects the final image. Names C<o0> through C<o7> are available.
Values include numbers, booleans, quoted strings, colors, vectors, and named
enum choices. C<let> binds reusable values or partial effect calls.

Numeric parameters accept C<osc(kind, min?, max?, speed?, offset?, seed?)>
automation values, evaluated against the render's normalized C<time> on every
render: C<kind> is one of C<sine>, C<tri>, C<saw>, C<sawInv>, C<square>,
C<noise>/C<noise1d>, or C<noise2d>, fields may nest further C<osc(...)> values,
and the resolved number scales into the parameter's declared range (integer
choice selectors round, matching the upstream contract).

=head1 ERRORS

Syntax and compilation failures throw C<Math::Fractal::Noisemaker::DSL::Error>
objects, which stringify as source name, line, column, and message. They expose
C<message>, C<source_name>, C<line>, and C<column> methods. Catch them with C<eval>;
ordinary argument errors may be plain string exceptions.

=cut
