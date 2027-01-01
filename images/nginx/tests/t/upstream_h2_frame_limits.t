#!/usr/bin/perl

# Copyright 2026 The Kubernetes Authors.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Our nginx patch 46 (nginx commit 975050798c): the limits of 1,000 PING and SETTINGS frames from an HTTP/2
# backend count per attempt, not over all attempts of a request. Each backend connection here sends 600
# frames, under the limit; the first closes without an answer, and the retry must succeed. More than 1,000
# frames on one connection are still refused. Drop this file with the patch.

###############################################################################

use warnings;
use strict;

use Test::More;

use IO::Socket::INET;
use Socket qw/ IPPROTO_TCP TCP_CORK /;

BEGIN { use FindBin; chdir($FindBin::Bin); }

use lib 'lib';
use Test::Nginx;
use Test::Nginx::HTTP2;

###############################################################################

select STDERR; $| = 1;
select STDOUT; $| = 1;

plan(skip_all => 'not linux') if $^O ne 'linux';

my $t = Test::Nginx->new()->has(qw/http http_v2 proxy grpc/)
	->write_file_expand('nginx.conf', <<'EOF');

%%TEST_GLOBALS%%

daemon off;

events {
}

http {
    %%TEST_GLOBALS_HTTP%%

    upstream backend {
        server 127.0.0.1:8081 max_fails=0;
        server 127.0.0.1:8081 max_fails=0;
    }

    server {
        listen       127.0.0.1:8080;
        server_name  localhost;

        # buffers that take all the frames of a connection in one read
        location /proxy/ {
            proxy_pass http://backend;
            proxy_http_version 2;
            proxy_buffer_size 64k;
            proxy_buffers 4 64k;
        }

        location /grpc/ {
            grpc_pass grpc://backend;
            grpc_buffer_size 64k;
        }
    }
}

EOF

$t->run_daemon(\&http_daemon);
$t->waitforsocket('127.0.0.1:' . port(8081));

$t->run()->plan(6);

###############################################################################

foreach my $type ('proxy', 'grpc') {
	like(http_get("/$type/ping/600"), qr/200 OK.*SEE-THIS/s,
		"$type: ping frames, next upstream");
	like(http_get("/$type/settings/600"), qr/200 OK.*SEE-THIS/s,
		"$type: settings frames, next upstream");
	like(http_get("/$type/ping/2000"), qr/502 Bad/,
		"$type: too many ping frames on each connection");
}

###############################################################################

# /TYPE/FRAME/COUNT: every connection sends COUNT frames in one write; the first connection for a path
# then closes, the next one answers

sub http_daemon {
	my $server = IO::Socket::INET->new(
		Proto => 'tcp',
		LocalHost => '127.0.0.1:' . port(8081),
		Listen => 5,
		Reuse => 1
	)
		or die "Can't create listening socket: $!\n";

	local $SIG{PIPE} = 'IGNORE';
	my %seen;

	while (my $client = $server->accept()) {
		Test::Nginx::log_core('||',
			"connection from " . $client->peerhost());
		$client->autoflush(1);
		$client->sysread(my $buf, 24) == 24 or next; # preface

		my $c = Test::Nginx::HTTP2->new(1, socket => $client,
			pure => 1, preface => "") or next;

		$c->h2_settings(0);
		$c->h2_settings(1);

		my $frames = $c->read(all => [{ fin => 4 }]);
		my ($frame) = grep { $_->{type} eq "HEADERS" } @$frames;
		next unless $frame;
		my $uri = $frame->{headers}{':path'};
		my (undef, undef, $type, $count) = split m!/!, $uri;

		# PING: 8 bytes of payload; SETTINGS: empty
		my $f = $type eq 'ping' ? pack("x2C2x5a8", 8, 0x6, 'payload!')
			: pack("x2C2x5", 0, 0x4);
		# corked until the shutdown below, all in one segment: when nginx can send its answers before it
		# sees the close, the next attempt reuses their buffers, and reused buffers do not count
		$client->setsockopt(IPPROTO_TCP, TCP_CORK, 1) or die $!;
		$c->raw_write($f x $count);

		if ($seen{$uri}++) {
			$c->new_stream({ body_more => 1, headers => [
				{ name => ':status', value => '200' },
				{ name => 'content-length', value => 8 },
			]}, $frame->{sid});
			$c->h2_body('SEE-THIS');
		}

		# a graceful close: nginx reads everything before it, no reset for its answers to the frames
		$client->shutdown(1);
		1 while $client->sysread($buf, 65536);
	}
}

###############################################################################
