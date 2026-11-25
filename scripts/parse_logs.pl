#!/usr/bin/env perl
# =============================================================================
# parse_logs.pl – Digital Payment Service Log Analyser
# =============================================================================
# PURPOSE
#   Parse structured JSON logs (or plain-text logs) from app.log, extract
#   key fields (timestamp, level, endpoint, status code, duration, error type),
#   and emit a human-readable summary report plus a machine-readable JSON file.
#
# USAGE
#   perl parse_logs.pl [OPTIONS] [logfile]
#
#   OPTIONS
#     --log=FILE        Path to log file (default: ../logs/app.log)
#     --out=FILE        Path for JSON report output (default: log_report.json)
#     --tail=N          Only process the last N lines (quick-scan mode)
#     --filter=PATTERN  Only include lines matching Perl regex PATTERN
#     --errors-only     Print only ERROR-level lines to stdout
#     --top=N           Show top N slowest endpoints / error types (default: 10)
#     --help            Show this help message
#
# EXAMPLES
#   perl parse_logs.pl
#   perl parse_logs.pl --log=/app/logs/app.log --top=5
#   perl parse_logs.pl --tail=500 --errors-only
#   perl parse_logs.pl --filter="payment_error"
# =============================================================================

use strict;
use warnings;
use Getopt::Long qw(GetOptions);
use JSON::PP;           # core module – no CPAN needed
use POSIX qw(strftime);
use Scalar::Util qw(looks_like_number);
use List::Util qw(sum max min);

# ─────────────────────────────────────────────
# CLI options
# ─────────────────────────────────────────────
my %opt = (
    log         => '../logs/app.log',
    out         => 'log_report.json',
    tail        => 0,       # 0 = all lines
    filter      => '',
    errors_only => 0,
    top         => 10,
    help        => 0,
);

GetOptions(
    'log=s'      => \$opt{log},
    'out=s'      => \$opt{out},
    'tail=i'     => \$opt{tail},
    'filter=s'   => \$opt{filter},
    'errors-only' => \$opt{errors_only},
    'top=i'      => \$opt{top},
    'help'       => \$opt{help},
) or die "Error parsing options. Use --help.\n";

if ($opt{help}) {
    print <<"HELP";
parse_logs.pl – Payment Service Log Analyser
Usage: perl parse_logs.pl [OPTIONS] [logfile]

Options:
  --log=FILE        Log file path (default: ../logs/app.log)
  --out=FILE        JSON output path (default: log_report.json)
  --tail=N          Process only last N lines
  --filter=PATTERN  Include only lines matching Perl regex PATTERN
  --errors-only     Print only ERROR lines to stdout
  --top=N           Top-N slowest / most frequent (default: 10)
  --help            Show this help
HELP
    exit 0;
}

# Allow positional log file arg
$opt{log} = $ARGV[0] if @ARGV;

# ─────────────────────────────────────────────
# Data accumulators
# ─────────────────────────────────────────────
my %counts_by_level;        # INFO => 123, ERROR => 45, ...
my %counts_by_status;       # 200 => 500, 500 => 10, ...
my %counts_by_endpoint;     # /api/v1/payments/initiate => 200
my %error_counts_by_type;   # db_connection_timeout => 7
my %durations_by_endpoint;  # endpoint => [d1, d2, ...]
my @error_lines;            # collect full ERROR/CRITICAL entries
my @stack_traces;           # collect stack trace snippets
my $total_lines   = 0;
my $parsed_lines  = 0;
my $skipped_lines = 0;
my ($min_ts, $max_ts) = (undef, undef);

# ─────────────────────────────────────────────
# Regexes for plain-text fallback parsing
# ─────────────────────────────────────────────
my $RE_PLAIN = qr/
    (\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})?)  # timestamp
    \s+
    (\w+)                                    # log level
    \s+
    (\S+)                                    # logger name
    \s+
    (.*)                                     # remainder
/x;

my $RE_STATUS      = qr/"status_code":\s*(\d{3})/;
my $RE_ENDPOINT    = qr/"path":\s*"([^"]+)"/;
my $RE_DURATION    = qr/"duration_seconds":\s*([\d.]+)/;
my $RE_ERROR_TYPE  = qr/"error_type":\s*"([^"]+)"/;
my $RE_STACK_TRACE = qr/Traceback \(most recent call last\)/;

# ─────────────────────────────────────────────
# Read file (with optional --tail)
# ─────────────────────────────────────────────
die "Log file not found: $opt{log}\n" unless -f $opt{log};

my @lines;
open(my $fh, '<:utf8', $opt{log}) or die "Cannot open $opt{log}: $!\n";
if ($opt{tail} > 0) {
    # Circular buffer for tail
    my @buf;
    while (my $line = <$fh>) {
        push @buf, $line;
        shift @buf if @buf > $opt{tail};
    }
    @lines = @buf;
} else {
    @lines = <$fh>;
}
close $fh;

# ─────────────────────────────────────────────
# Parse loop
# ─────────────────────────────────────────────
my $json = JSON::PP->new->allow_nonref->utf8;
my $in_stack_trace = 0;
my $stack_buf = '';

for my $raw_line (@lines) {
    chomp(my $line = $raw_line);
    $total_lines++;

    # Apply user filter
    next if $opt{filter} && $line !~ /$opt{filter}/;

    # ── Try JSON parse first ──────────────────
    my $rec = eval { $json->decode($line) };
    if ($@ || ref($rec) ne 'HASH') {
        # ── Fallback: plain-text regex ────────
        if ($line =~ $RE_PLAIN) {
            my ($ts, $level, $logger, $rest) = ($1, $2, $3, $4);
            $rec = { timestamp => $ts, level => $level, logger => $logger, event => $rest };

            # Extract embedded fields from remainder
            if ($rest =~ $RE_STATUS)   { $rec->{status_code}      = $1 + 0 }
            if ($rest =~ $RE_ENDPOINT) { $rec->{path}             = $1     }
            if ($rest =~ $RE_DURATION) { $rec->{duration_seconds} = $1 + 0 }
            if ($rest =~ $RE_ERROR_TYPE){ $rec->{error_type}      = $1     }
        } else {
            # Possibly a stack trace continuation
            if ($line =~ $RE_STACK_TRACE) {
                $in_stack_trace = 1;
                $stack_buf = $line . "\n";
            } elsif ($in_stack_trace) {
                $stack_buf .= $line . "\n";
                if ($line =~ /^\S/ && $line !~ /^\s/) {
                    push @stack_traces, $stack_buf;
                    $in_stack_trace = 0;
                    $stack_buf = '';
                }
            }
            $skipped_lines++;
            next;
        }
    }

    $parsed_lines++;

    # ── Accumulate stats ──────────────────────
    my $level    = uc($rec->{level}  // 'UNKNOWN');
    my $ts       = $rec->{timestamp} // $rec->{ts} // '';
    my $endpoint = $rec->{path}      // $rec->{endpoint} // '';
    my $status   = $rec->{status_code} // 0;
    my $dur      = $rec->{duration_seconds};

    $counts_by_level{$level}++;

    # Timestamp range
    $min_ts = $ts if !defined $min_ts || $ts lt $min_ts;
    $max_ts = $ts if !defined $max_ts || $ts gt $max_ts;

    if ($status) {
        $counts_by_status{$status}++;
        $counts_by_endpoint{$endpoint}++ if $endpoint;
    }

    if ($dur && $endpoint) {
        push @{$durations_by_endpoint{$endpoint}}, $dur + 0;
    }

    if ($level =~ /^(ERROR|CRITICAL)/) {
        my $err_type = $rec->{error_type} // $rec->{event} // 'unknown';
        $error_counts_by_type{$err_type}++;
        push @error_lines, {
            timestamp  => $ts,
            level      => $level,
            error_type => $err_type,
            message    => $rec->{message} // $rec->{event} // '',
        };
        print "ERROR | $ts | $err_type\n" if $opt{errors_only};
    }

    if ($rec->{stack_trace} || ($rec->{traceback} // '')) {
        push @stack_traces, $rec->{stack_trace} // $rec->{traceback} // '';
    }
}

# Flush open stack trace
push @stack_traces, $stack_buf if $in_stack_trace && $stack_buf;

# ─────────────────────────────────────────────
# Compute per-endpoint latency stats
# ─────────────────────────────────────────────
my %endpoint_stats;
for my $ep (keys %durations_by_endpoint) {
    my @d = sort { $a <=> $b } @{$durations_by_endpoint{$ep}};
    my $n = scalar @d;
    next unless $n;
    $endpoint_stats{$ep} = {
        count   => $n,
        p50     => _percentile(\@d, 0.50),
        p95     => _percentile(\@d, 0.95),
        p99     => _percentile(\@d, 0.99),
        avg     => _round(sum(@d) / $n, 4),
        max     => _round($d[-1], 4),
        min     => _round($d[0], 4),
    };
}

# Top-N slowest by P95
my @slowest = sort { $endpoint_stats{$b}{p95} <=> $endpoint_stats{$a}{p95} }
              keys %endpoint_stats;
my @top_slow = @slowest[0 .. min($opt{top} - 1, $#slowest)];

# Top-N error types
my @top_errors = sort { $error_counts_by_type{$b} <=> $error_counts_by_type{$a} }
                 keys %error_counts_by_type;
my @top_errs_trimmed = @top_errors[0 .. min($opt{top} - 1, $#top_errors)];

# ─────────────────────────────────────────────
# Human-readable report
# ─────────────────────────────────────────────
my $hr = '-' x 72;
my $now = strftime('%Y-%m-%d %H:%M:%S UTC', gmtime);

print "\n$hr\n";
print "  PAYMENT SERVICE LOG ANALYSIS REPORT\n";
print "  Generated : $now\n";
print "  Log file  : $opt{log}\n";
printf "  Time span : %s  →  %s\n", $min_ts // 'N/A', $max_ts // 'N/A';
print "$hr\n\n";

printf "  Total lines   : %6d\n", $total_lines;
printf "  Parsed lines  : %6d\n", $parsed_lines;
printf "  Skipped lines : %6d\n", $skipped_lines;
printf "  Error lines   : %6d\n", scalar(@error_lines);
printf "  Stack traces  : %6d\n", scalar(@stack_traces);
print "\n";

# Log level breakdown
print "── LOG LEVEL BREAKDOWN ─────────────────────────────────────\n";
for my $lvl (sort keys %counts_by_level) {
    printf "  %-10s : %d\n", $lvl, $counts_by_level{$lvl};
}
print "\n";

# HTTP status codes
if (%counts_by_status) {
    print "── HTTP STATUS CODE DISTRIBUTION ────────────────────────────\n";
    for my $st (sort { $a <=> $b } keys %counts_by_status) {
        printf "  %s : %d\n", $st, $counts_by_status{$st};
    }
    print "\n";
}

# Top error types
if (@top_errs_trimmed) {
    print "── TOP ERROR TYPES ──────────────────────────────────────────\n";
    printf "  %-40s  %s\n", "Error Type", "Count";
    printf "  %-40s  %s\n", '-' x 40, '-' x 10;
    for my $et (@top_errs_trimmed) {
        printf "  %-40s  %d\n", substr($et, 0, 40), $error_counts_by_type{$et};
    }
    print "\n";
}

# Slowest endpoints
if (@top_slow) {
    print "── SLOWEST ENDPOINTS (by P95 latency) ───────────────────────\n";
    printf "  %-40s  %8s  %8s  %8s  %6s\n", "Endpoint", "P50(s)", "P95(s)", "P99(s)", "Count";
    printf "  %-40s  %8s  %8s  %8s  %6s\n", '-'x40, '-'x8, '-'x8, '-'x8, '-'x6;
    for my $ep (@top_slow) {
        my $s = $endpoint_stats{$ep};
        printf "  %-40s  %8.4f  %8.4f  %8.4f  %6d\n",
            substr($ep, 0, 40), $s->{p50}, $s->{p95}, $s->{p99}, $s->{count};
    }
    print "\n";
}

# Recent errors
if (@error_lines) {
    my @recent = reverse @error_lines;
    @recent = @recent[0 .. min(4, $#recent)];
    print "── MOST RECENT ERRORS (last 5) ──────────────────────────────\n";
    for my $e (@recent) {
        printf "  [%s] %-20s : %s\n",
            $e->{timestamp} // '', $e->{error_type} // '', substr($e->{message} // '', 0, 60);
    }
    print "\n";
}

print "$hr\n";
print "  Full JSON report → $opt{out}\n";
print "$hr\n\n";

# ─────────────────────────────────────────────
# Write JSON report
# ─────────────────────────────────────────────
my %report = (
    generated_at     => $now,
    log_file         => $opt{log},
    time_span        => { from => $min_ts, to => $max_ts },
    line_counts      => { total => $total_lines, parsed => $parsed_lines, skipped => $skipped_lines },
    log_levels       => \%counts_by_level,
    http_status_codes => \%counts_by_status,
    endpoint_request_counts => \%counts_by_endpoint,
    endpoint_latency_stats  => \%endpoint_stats,
    top_slowest_endpoints   => [
        map { { endpoint => $_, %{$endpoint_stats{$_}} } } @top_slow
    ],
    error_type_counts => \%error_counts_by_type,
    top_error_types   => [
        map { { error_type => $_, count => $error_counts_by_type{$_} } } @top_errs_trimmed
    ],
    stack_trace_count => scalar(@stack_traces),
    recent_errors     => [reverse @error_lines][-5..-1] // [],
);

open(my $jfh, '>:utf8', $opt{out}) or die "Cannot write JSON: $!\n";
print $jfh $json->pretty->encode(\%report);
close $jfh;

# ─────────────────────────────────────────────
# Helper subs
# ─────────────────────────────────────────────
sub _percentile {
    my ($sorted_ref, $p) = @_;
    my @arr = @$sorted_ref;
    return 0 unless @arr;
    my $idx = $p * ($#arr);
    my $lo  = int($idx);
    my $hi  = $lo + 1;
    $hi = $#arr if $hi > $#arr;
    my $frac = $idx - $lo;
    return _round($arr[$lo] * (1 - $frac) + $arr[$hi] * $frac, 4);
}

sub _round {
    my ($val, $dp) = @_;
    return 0 unless defined $val && looks_like_number($val);
    return sprintf("%.${dp}f", $val) + 0;
}

__END__

=head1 NAME

parse_logs.pl - Digital Payment Service Log Analyser

=head1 SYNOPSIS

    perl parse_logs.pl [--log=FILE] [--out=FILE] [--tail=N]
                       [--filter=PATTERN] [--errors-only] [--top=N] [--help]

=head1 DESCRIPTION

Parses structured JSON (or plain-text fallback) application logs, extracts
HTTP status codes, endpoint paths, request durations, error types, and stack
traces, then outputs:

  1. A human-readable summary table to STDOUT
  2. A machine-readable JSON report (--out)

=head1 SEE ALSO

simulate_incident.sh, recover_incident.sh

=cut
