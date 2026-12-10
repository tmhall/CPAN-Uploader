use v5.12.0;
use warnings;

use Test::More tests => 19;

use File::Spec ();
use File::Temp qw(tempdir);
use HTTP::Response;
use LWP::Protocol;

use CPAN::Uploader;

{
  package Logging::Uploader;
  our @ISA = ('CPAN::Uploader');
  sub log { my ($self, $message) = @_; push @{ $self->{logged} }, $message }
}

# Answers every http request in place of PAUSE, with the reply in $reply, and
# keeps the requests in @requests
my ($reply, @requests);

{
  package Fake::PAUSE;
  our @ISA = ('LWP::Protocol');

  sub request {
    my ($self, $request) = @_;
    push @requests, $request;

    my ($code, $body) = @$reply;
    my $type = $body =~ /\A\{/ ? 'application/json' : 'text/html';
    my $response = HTTP::Response->new($code, undef, [ 'Content-Type' => $type ], $body);
    $response->request($request);

    return $response;
  }
}

LWP::Protocol::implementor(http => 'Fake::PAUSE');

my $token = 'TESTUSER:token-id-1:secret-1';

# Uploads this test file with the token and returns the error and log
sub upload_with_token {
  my (%arg) = @_;

  $reply = delete $arg{reply};
  @requests = ();

  my @logged;
  eval {
    Logging::Uploader->upload_file($0, {
      token      => $token,
      upload_uri => 'http://pause.test/api/upload',
      logged     => \@logged,
      %arg,
    });
  };

  return ($@, \@logged);
}

{
  my ($error, $logged) = upload_with_token(reply => [ 200, '{"result":"Upload succeeded"}' ]);
  my ($request) = @requests;

  is($request->uri, 'http://pause.test/api/upload', 'a token upload is POSTed to the API');
  is($request->header('Authorization'), "Bearer $token", '...with the token as a bearer token');
  like(
    $request->content,
    qr{name="file"; filename="03-upload-with-token\.t"},
    '...and the file as the file field',
  );
  my @fields = $request->content =~ /^Content-Disposition: form-data; name="([^"]+)"/mg;
  is_deeply(\@fields, [ 'file' ], '...and none of the web form');
  is($logged->[-1], 'PAUSE accepted 03-upload-with-token.t: Upload succeeded', "...and logs PAUSE's answer");
}

{
  my ($error) = upload_with_token(reply => [ 409, '{"error":"Duplicated"}' ]);
  is($error, "PAUSE refused 03-upload-with-token.t (HTTP 409): Duplicated\n", "a refusal gives PAUSE's reason");
}

{
  my ($error) = upload_with_token(reply => [ 400, '{"error":["Invalid scope","Try again"]}' ]);
  like($error, qr{: Invalid scope; Try again\n\z}, '...or all of its reasons');
}

{
  # When PAUSE's API refuses a token, its error handler fails, and the reason
  # is only in the stash dump on Mojolicious's error page
  my $page = '<pre>{ &quot;.pause&quot; =&gt; { &quot;ERROR&quot; =&gt; [ &quot;Invalid token&quot; ] } }</pre>';
  my ($error) = upload_with_token(reply => [ 500, $page ], retries => 2);

  like($error, qr{\(HTTP 500\): Invalid token\n}, '...even from the error page');
  like($error, qr{generate a new one on PAUSE}, '...and says what to do about an invalid token');
  is(scalar @requests, 1, "...and isn't retried, though it's a 500");
}

{
  my ($error) = upload_with_token(reply => [ 502, '<html>Bad Gateway</html>' ]);
  like($error, qr{\Arequest failed with error code 502\n}, 'a 5xx with no reason is an ordinary failure');
}

{
  my ($error, $logged) = upload_with_token(reply => [ 200, '{"result":"Upload succeeded"}' ], debug => 1);
  my $log = join "\n", @$logged;

  like($log, qr{^Authorization: Bearer \(token hidden\)$}m, 'debug output shows the header');
  unlike($log, qr{secret-1}, '...without the token');
}

eval { CPAN::Uploader->new({ token => $token, subdir => 'Some-Dir' }) };
like($@, qr{\Asubdir can't be used with token}, 'a token refuses a subdir');

# cpan-upload runs on its own, so these check what it says.  Its uploads go to
# a closed port, and HOME is a new directory, so it never reads your ~/.pause.
my $home = tempdir(CLEANUP => 1);

{
  my $token_file = write_file('pause-token', "$token\n", 0600);
  my $output = run_cpan_upload('--token-file', $token_file, $0);

  like($output, qr{^POSTing upload for \S+ to http://127\.0\.0\.1:9/api/upload$}m, 'cpan-upload --token-file uploads with the token');
}

{
  my $dot_pause = write_file('.pause', "token $token\n");
  my $output = run_cpan_upload($0);
  unlink $dot_pause;

  like($output, qr{^POSTing upload for \S+ to http://127\.0\.0\.1:9/api/upload$}m, '...and so does a token in .pause');
}

{
  my $token_file = write_file('readable-token', "$token\n", 0644);
  my $output = run_cpan_upload('--token-file', $token_file, $0);

  like($output, qr{can be read or changed by others}, 'cpan-upload refuses a token file others can read');
}

{
  my $token_file = write_file('not-a-token', "secret-only\n", 0600);
  my $output = run_cpan_upload('--token-file', $token_file, $0);

  like($output, qr{should hold one PAUSE token}, '...or one with no token');
  unlike($output, qr{secret-only}, '...without printing what it holds');
}

sub write_file {
  my ($name, $content, $mode) = @_;

  my $path = File::Spec->catfile($home, $name);
  open my $fh, '>', $path or die "can't write $path: $!";
  print {$fh} $content;
  close $fh or die "can't close $path: $!";
  chmod $mode, $path or die "can't chmod $path: $!" if defined $mode;

  return $path;
}

# Runs bin/cpan-upload and returns everything it printed
sub run_cpan_upload {
  my (@args) = @_;

  local $ENV{HOME} = $home;
  local $ENV{CPAN_UPLOADER_API_UPLOAD_URI} = 'http://127.0.0.1:9/api/upload';

  my $output_file = File::Spec->catfile($home, 'output');

  open my $stdout, '>&', \*STDOUT or die "can't save STDOUT: $!";
  open my $stderr, '>&', \*STDERR or die "can't save STDERR: $!";
  open my $stdin,  '<&', \*STDIN  or die "can't save STDIN: $!";

  open STDOUT, '>', $output_file or die "can't redirect STDOUT: $!";
  open STDERR, '>&', \*STDOUT    or die "can't redirect STDERR: $!";
  open STDIN,  '<', File::Spec->devnull or die "can't redirect STDIN: $!";

  system $^X, '-Ilib', File::Spec->catfile('bin', 'cpan-upload'), @args;

  open STDOUT, '>&', $stdout or die "can't restore STDOUT: $!";
  open STDERR, '>&', $stderr or die "can't restore STDERR: $!";
  open STDIN,  '<&', $stdin  or die "can't restore STDIN: $!";

  open my $fh, '<', $output_file or die "can't read $output_file: $!";
  my $output = do { local $/; <$fh> };

  return $output;
}
