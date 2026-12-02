#!/bin/bash
# Read-only: as root, a forked perl child repeats the drop steps of DROP_PL in collect.sh and prints numeric ids after each step.
set -u
# DIAG-GUARD-BEGIN
if [ "${EUID}" != "0" ]; then
  echo "refusing: run as root: sudo /bin/bash scripts/mac-audit/tests/drop-diagnostic.sh" >&2
  exit 1
fi
case "${SUDO_UID:-}" in
  '' | *[!0-9]*)
    echo "refusing: SUDO_UID is not a number" >&2
    exit 1
    ;;
esac
if [ "${#SUDO_UID}" -gt 9 ] || [ "${SUDO_UID}" -lt 500 ]; then
  echo "refusing: SUDO_UID is not a user uid (500 and up)" >&2
  exit 1
fi
# DIAG-GUARD-END
echo "directory groups of uid ${SUDO_UID}: $(/usr/bin/id -G "${SUDO_UID}")"
# kernel = raw getgroups syscall (79); perl = $), which goes through the directory service.
PL="use POSIX (); \$| = 1; my \$u = \$ARGV[0]; my \$g = (getpwuid(\$u))[3]; die qq(no primary gid for uid \$u\\n) unless defined \$g && \$g > 0;
sub k { my \$b = qq(\\0) x 64; my \$n = syscall(79, 16, \$b); return \$n < 1 ? q(error ) . (\$! + 0) : join(q( ), (unpack(q(L16), \$b))[0 .. \$n - 1]); }
sub show { printf qq(%-13s ruid=%d euid=%d rgid=%d egid=%d kernel=[%s] perl=[%s]\\n), \$_[0], POSIX::getuid(), POSIX::geteuid(), POSIX::getgid(), POSIX::getegid(), k(), \$); }
my \$pid = fork; die qq(fork failed\\n) unless defined \$pid;
if (\$pid) { waitpid(\$pid, 0); print q(child exit=), \$? >> 8, qq(\\n); exit 0; }
print qq(target uid=\$u gid=\$g\\n); show(q(before));
\$! = 0; \$) = qq(\$g \$g); print q(setgroups errno=), \$! + 0, qq(\\n); show(q(after-groups));
print q(setgid ok=), (POSIX::setgid(\$g) ? 1 : 0), qq(\\n); show(q(after-setgid));
print q(setuid ok=), (POSIX::setuid(\$u) ? 1 : 0), qq(\\n); show(q(after-setuid));
print q(setuid0 ok=), (POSIX::setuid(0) ? 1 : 0), qq( (must be 0)\\n); show(q(final));
POSIX::_exit(0);"
/usr/bin/perl -e "${PL}" "${SUDO_UID}"
