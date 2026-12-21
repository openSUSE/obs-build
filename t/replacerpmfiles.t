#!/usr/bin/perl -w

use strict;
use Test::More;
use File::Path qw{make_path};
use File::Spec;
use File::Temp qw{tempdir};
use FindBin;
use Digest::MD5 ();
use Digest::SHA ();

my $root = File::Spec->rel2abs($FindBin::Bin);
while ($root ne File::Spec->rootdir && !-f "$root/replacerpmfiles") {
  $root = File::Spec->rel2abs(File::Spec->catdir($root, '..'));
}
die("cannot find replacerpmfiles\n") unless -f "$root/replacerpmfiles";
# make replacerpmfiles use the modules from the repository
$ENV{'BUILD_DIR'} = $root;

# we need a full rpm toolchain for this test
for my $tool (qw{rpmbuild rpm rpm2cpio cpio gzip zstd}) {
  my $found;
  for my $dir (split /:/, $ENV{'PATH'} || '') {
    if (-x "$dir/$tool") { $found = 1; last }
  }
  plan(skip_all => "$tool not found") unless $found;
}

my $replacerpmfiles = "$root/replacerpmfiles";
my $tmp = tempdir('replacerpmfiles-XXXXXX', TMPDIR => 1, CLEANUP => 1);

# run a command and return its exit status and combined stdout+stderr
sub run {
  my (@args) = @_;
  my $pid = open(my $fd, '-|');
  die("fork: $!\n") unless defined $pid;
  if (!$pid) {
    open(STDERR, '>&', \*STDOUT);
    exec @args;
    exit(127);
  }
  my $out = do { local $/; <$fd> };
  close($fd);
  return ($? >> 8, $out || '');
}

# build a test package, returns the path of the produced rpm
sub buildpkg {
  my ($name, $payload) = @_;
  my $top = "$tmp/$name";
  make_path("$top/BUILD", "$top/RPMS", "$top/SRPMS", "$top/SOURCES", "$top/SPECS", "$top/BUILDROOT");
  open(my $sf, '>', "$top/SPECS/$name.spec") || die("$top/SPECS/$name.spec: $!\n");
  print $sf <<"EOSPEC";
Name: $name
Version: 1
Release: 1
Summary: replacerpmfiles test package
License: MIT
BuildArch: noarch
%define debug_package %{nil}
%description
test
%build
echo original-content > one.txt
printf 'AAAA' > same.txt
printf '#!/bin/sh\\necho hi\\n' > script.sh
chmod 700 script.sh
mkdir -p sub
echo nested > sub/nested.txt
%install
rm -rf %{buildroot}
mkdir -p %{buildroot}%{_datadir}/$name/sub
cp one.txt same.txt script.sh %{buildroot}%{_datadir}/$name/
cp sub/nested.txt %{buildroot}%{_datadir}/$name/sub/
ln -s one.txt %{buildroot}%{_datadir}/$name/link
cp script.sh %{buildroot}%{_datadir}/$name/hard1
ln %{buildroot}%{_datadir}/$name/hard1 %{buildroot}%{_datadir}/$name/hard2
%files
%{_datadir}/$name
EOSPEC
  close($sf);
  my ($rc, $out) = run('rpmbuild', '-bb', '--noclean', "--define", "_topdir $top", "--define", "_binary_payload $payload", "$top/SPECS/$name.spec");
  die("rpmbuild failed for $name:\n$out\n") if $rc != 0;
  my @rpms = glob("$top/RPMS/*/$name-1-1.*.rpm");
  die("no rpm built for $name\n") if @rpms != 1;
  return $rpms[0];
}

# per file name -> [size, mode, digest, mtime] of a package
sub filedump {
  my ($rpm) = @_;
  my ($rc, $out) = run('rpm', '-qp', '--qf', '[%{FILENAMES}|%{FILESIZES}|%{FILEMODES}|%{FILEDIGESTS}|%{FILEMTIMES}\\n]', $rpm);
  die("rpm -qp $rpm failed\n") if $rc != 0;
  my %dump;
  for my $line (split /\n/, $out) {
    my @f = split /\|/, $line;
    $dump{$f[0]} = [@f[1 .. 4]];
  }
  return \%dump;
}

# extract a single file from a package, returns its content
sub cpiocontent {
  my ($rpm, $path) = @_;
  my $file = "$tmp/extract.$$";
  my $rc = system("rpm2cpio '$rpm' | cpio --quiet -i --to-stdout \".$path\" > '$file'");
  die("rpm2cpio $rpm failed\n") if $rc != 0;
  open(my $fd, '<', $file) || die("$file: $!\n");
  binmode($fd);
  local $/;
  my $content = <$fd>;
  close($fd);
  unlink $file;
  return $content || '';
}

# a header tag of a package
sub qtag {
  my ($rpm, $tag) = @_;
  my ($rc, $out) = run('rpm', '-qp', '--qf', "%{$tag}", $rpm);
  die("rpm -qp $rpm failed\n") if $rc != 0;
  return $out;
}

# compute a file digest the way rpm does it
sub digestof {
  my ($algo, $content) = @_;
  return Digest::MD5::md5_hex($content) if $algo == 1;
  return Digest::SHA::sha1_hex($content) if $algo == 2;
  return Digest::SHA::sha224_hex($content) if $algo == 11;
  return Digest::SHA::sha384_hex($content) if $algo == 9;
  return Digest::SHA::sha512_hex($content) if $algo == 10;
  return Digest::SHA::sha256_hex($content);
}

sub writefile {
  my ($name, $content) = @_;
  my $file = "$tmp/$name";
  open(my $fd, '>', $file) || die("$file: $!\n");
  binmode($fd);
  print $fd $content;
  close($fd);
  return $file;
}

my $newcontent = "patched content, much longer than before\n";
my $newfile = writefile('newcontent', $newcontent);
my $samefile = writefile('samecontent', 'BBBB');

{
  my ($rc) = run($replacerpmfiles);
  isnt($rc, 0, 'no arguments fails');
  ($rc) = run($replacerpmfiles, '--help');
  is($rc, 0, '--help works');
}

for my $compr (['gzip', 'w.gzdio'], ['zstd', 'w19.zstdio']) {
  my ($cname, $payload) = @$compr;
  my $rpm = buildpkg("t-$cname", $payload);
  my $datadir = "/usr/share/t-$cname";
  my $algo = qtag($rpm, 'FILEDIGESTALGO');
  my $osize = qtag($rpm, 'SIZE');
  my $odump = filedump($rpm);

  # replace the content of a file
  my $out = "$tmp/$cname-out.rpm";
  my ($rc, $rout) = run($replacerpmfiles, '-o', $out, $rpm, "$datadir/one.txt=$newfile");
  is($rc, 0, "$cname: replace ok") or diag($rout);
  ok(-f $out, "$cname: output created");
  ($rc, $rout) = run('rpm', '-K', $out);
  is($rc, 0, "$cname: rpm -K accepts the result") or diag($rout);

  # the content is replaced, the attributes are kept
  is(cpiocontent($out, "$datadir/one.txt"), $newcontent, "$cname: content replaced");
  is(cpiocontent($out, "$datadir/script.sh"), "#!/bin/sh\necho hi\n", "$cname: other content untouched");
  my $ndump = filedump($out);
  is_deeply($ndump->{"$datadir/one.txt"}, [length($newcontent), $odump->{"$datadir/one.txt"}->[1], digestof($algo, $newcontent), $odump->{"$datadir/one.txt"}->[3]], "$cname: size, digest, mode and mtime of the replaced file");
  for my $f ("$datadir/script.sh", "$datadir/same.txt", "$datadir/sub/nested.txt", "$datadir/link", "$datadir/hard1", "$datadir/hard2") {
    is_deeply($ndump->{$f}, $odump->{$f}, "$cname: $f unchanged");
  }
  is(qtag($out, 'SIZE'), $osize + length($newcontent) - $odump->{"$datadir/one.txt"}->[0], "$cname: package size");

  # replacing with content of the same size
  my $sameout = "$tmp/$cname-same.rpm";
  ($rc, $rout) = run($replacerpmfiles, '-o', $sameout, $rpm, "$datadir/same.txt=$samefile");
  is($rc, 0, "$cname: same size replace ok") or diag($rout);
  is(cpiocontent($sameout, "$datadir/same.txt"), 'BBBB', "$cname: same size content");
  ($rc, $rout) = run('rpm', '-K', $sameout);
  is($rc, 0, "$cname: rpm -K accepts the same size result") or diag($rout);

  # multiple files in one run
  my $multiout = "$tmp/$cname-multi.rpm";
  ($rc, $rout) = run($replacerpmfiles, '-o', $multiout, $rpm, "$datadir/one.txt=$newfile", "$datadir/sub/nested.txt=$samefile");
  is($rc, 0, "$cname: multiple replaces ok") or diag($rout);
  is(cpiocontent($multiout, "$datadir/one.txt"), $newcontent, "$cname: multiple: first file");
  is(cpiocontent($multiout, "$datadir/sub/nested.txt"), 'BBBB', "$cname: multiple: second file");
  ($rc, $rout) = run('rpm', '-K', $multiout);
  is($rc, 0, "$cname: rpm -K accepts the multiple result") or diag($rout);

  # the original file is not touched by -o
  is_deeply(filedump($rpm), $odump, "$cname: input rpm untouched");

  # in-place modification
  my $inplace = "$tmp/$cname-inplace.rpm";
  system("cp", $rpm, $inplace) == 0 or die("cp failed\n");
  ($rc, $rout) = run($replacerpmfiles, $inplace, "$datadir/script.sh=$newfile");
  is($rc, 0, "$cname: in-place replace ok") or diag($rout);
  is(cpiocontent($inplace, "$datadir/script.sh"), $newcontent, "$cname: in-place content");
  is_deeply(filedump($inplace)->{"$datadir/script.sh"}, [length($newcontent), $odump->{"$datadir/script.sh"}->[1], digestof($algo, $newcontent), $odump->{"$datadir/script.sh"}->[3]], "$cname: in-place keeps mode 700 and mtime");
  ($rc, $rout) = run('rpm', '-K', $inplace);
  is($rc, 0, "$cname: rpm -K accepts the in-place result") or diag($rout);

  # error cases, the output file must not be created
  my $rejout = "$tmp/$cname-rejected.rpm";
  for my $t (
    ["$datadir/link=$newfile", qr/not a regular file/, 'symlink'],
    ["$datadir/hard1=$newfile", qr/hard link/, 'hardlink'],
    ["$datadir/doesnotexist=$newfile", qr/no .* in package/, 'missing path'],
    ["$datadir/one.txt=$tmp/nonexistent-local", qr/no such file/, 'missing local file'],
    ["justapath", qr/expected path-in-rpm/, 'bad argument'],
  ) {
    my ($arg, $re, $desc) = @$t;
    my ($erc, $eout) = run($replacerpmfiles, '-o', $rejout, $rpm, $arg);
    isnt($erc, 0, "$cname: $desc rejected");
    like($eout, $re, "$cname: $desc error message");
    ok(!-e $rejout, "$cname: $desc leaves no output file");
  }

  # --strip-only must not change the payload or the file list
  my $stripped = "$tmp/$cname-stripped.rpm";
  ($rc, $rout) = run($replacerpmfiles, '--strip-only', '-o', $stripped, $rpm);
  is($rc, 0, "$cname: --strip-only ok") or diag($rout);
  ($rc, $rout) = run('rpm', '-K', $stripped);
  is($rc, 0, "$cname: rpm -K accepts the stripped rpm") or diag($rout);
  is_deeply(filedump($stripped), $odump, "$cname: --strip-only keeps the file list");
  my $po = "$tmp/$cname-p1";
  my $ps = "$tmp/$cname-p2";
  system("rpm2cpio '$rpm' > '$po' && rpm2cpio '$stripped' > '$ps'") == 0 or die("rpm2cpio failed\n");
  ($rc) = run('cmp', '-s', $po, $ps);
  is($rc, 0, "$cname: --strip-only keeps the payload");

  # --strip-only is idempotent
  my $stripped2 = "$tmp/$cname-stripped2.rpm";
  ($rc, $rout) = run($replacerpmfiles, '--strip-only', '-o', $stripped2, $stripped);
  is($rc, 0, "$cname: second --strip-only ok") or diag($rout);
  ($rc) = run('cmp', '-s', $stripped, $stripped2);
  is($rc, 0, "$cname: second --strip-only is a no-op");
}

done_testing();
