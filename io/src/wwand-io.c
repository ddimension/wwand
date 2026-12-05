// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 André Valentin <avalentin@marcant.net>
/*
 * ucode-mod-wwand-io — minimal message-oriented I/O for wwand.
 *
 * Provides non-blocking open/read/write on QMI control character devices
 * (/dev/cdc-wdmX, where one read(2) returns exactly one QMUX message) and
 * raw tty access for AT commands. All protocol logic lives in ucode.
 *
 *   import * as qmit from 'wwand_io';
 *
 *   let h = qmit.open("/dev/cdc-wdm0");
 *   h.fileno();          // int, for uloop.handle()
 *   h.read();            // one message | null (EAGAIN) | false (device gone)
 *   h.write(buf);        // bytes written | false on error
 *   h.close();
 *
 *   let t = qmit.open_tty("/dev/ttyUSB2", 115200);
 *   qmit.last_error();   // string | null
 */

/* pipe2() */
#define _GNU_SOURCE

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <endian.h>
#include <arpa/inet.h>
#include <net/if.h>
#include <signal.h>
#include <stdio.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

#include <linux/if_link.h>
#include <linux/wwan.h>
#include <linux/netlink.h>
#include <linux/rtnetlink.h>
#include <linux/genetlink.h>
#include <linux/qrtr.h>

#include <ucode/module.h>

/* AF_QIPCRTR (the QRTR address family) predates some libc headers */
#ifndef AF_QIPCRTR
#define AF_QIPCRTR 42
#endif

/* larger than max supported QMAP aggregation size (31 KiB) + QMUX header */
#define QMIT_READ_BUFSIZE (32 * 1024)

static uc_resource_type_t *transport_type;
static int last_errno;

typedef struct {
	int fd;       /* primary/read fd (nonblock): device, or a child's stdout */
	int wfd;      /* spawn: write fd to the child's stdin; -1 for devices */
	int pid;      /* spawn: child pid (reaped on close); -1 for devices */
	bool is_tty;
} wwand_io_t;

static uc_value_t *
qmit_last_error(uc_vm_t *vm, size_t nargs)
{
	if (!last_errno)
		return NULL;

	return ucv_string_new(strerror(last_errno));
}

static wwand_io_t *
qmit_this(uc_vm_t *vm)
{
	wwand_io_t **tp = uc_fn_this("wwand.io");

	return (tp && *tp) ? *tp : NULL;
}

static uc_value_t *
qmit_open_common(uc_vm_t *vm, const char *path, bool is_tty, int baud)
{
	wwand_io_t *t;
	int fd;

	last_errno = 0;

	fd = open(path, O_RDWR | O_NONBLOCK | O_NOCTTY | O_CLOEXEC);

	if (fd < 0) {
		last_errno = errno;

		return NULL;
	}

	if (is_tty) {
		struct termios tio;
		speed_t speed;

		if (tcgetattr(fd, &tio) < 0) {
			last_errno = errno;
			close(fd);

			return NULL;
		}

		cfmakeraw(&tio);
		tio.c_cflag |= CLOCAL | CREAD;
		tio.c_cflag &= ~CRTSCTS;
		tio.c_cc[VMIN] = 0;
		tio.c_cc[VTIME] = 0;

		switch (baud) {
		case 9600:    speed = B9600;    break;
		case 19200:   speed = B19200;   break;
		case 38400:   speed = B38400;   break;
		case 57600:   speed = B57600;   break;
		case 0:
		case 115200:  speed = B115200;  break;
		case 230400:  speed = B230400;  break;
		case 460800:  speed = B460800;  break;
		case 921600:  speed = B921600;  break;
		default:
			last_errno = EINVAL;
			close(fd);

			return NULL;
		}

		cfsetispeed(&tio, speed);
		cfsetospeed(&tio, speed);

		if (tcsetattr(fd, TCSANOW, &tio) < 0) {
			last_errno = errno;
			close(fd);

			return NULL;
		}

		tcflush(fd, TCIOFLUSH);
	}

	t = calloc(1, sizeof(*t));

	if (!t) {
		last_errno = ENOMEM;
		close(fd);

		return NULL;
	}

	t->fd = fd;
	t->wfd = -1;
	t->pid = -1;
	t->is_tty = is_tty;

	return uc_resource_new(transport_type, t);
}

static void
free_argv(char **args)
{
	size_t k;

	if (!args)
		return;

	for (k = 0; args[k]; k++)
		free(args[k]);

	free(args);
}

/*
 * spawn(argv) — fork/exec argv[] with the child's stdin and stdout wired to
 * pipes; the child's stderr is inherited (redirect it in the argv via a shell
 * if needed). The returned handle reads (non-blocking) the child's stdout and
 * writes to its stdin, so a uloop.handle() drain loop can bridge a line
 * protocol without ever blocking the daemon. close() reaps the child and
 * returns its exit status.
 */
static uc_value_t *
qmit_spawn(uc_vm_t *vm, size_t nargs)
{
	uc_value_t *argv = uc_fn_arg(0);
	wwand_io_t *t;
	char **args;
	size_t n, i;
	int in[2], out[2], fl;
	pid_t pid;

	last_errno = 0;

	if (ucv_type(argv) != UC_ARRAY || (n = ucv_array_length(argv)) == 0) {
		last_errno = EINVAL;

		return NULL;
	}

	args = calloc(n + 1, sizeof(*args));

	if (!args) {
		last_errno = ENOMEM;

		return NULL;
	}

	for (i = 0; i < n; i++) {
		uc_value_t *a = ucv_array_get(argv, i);

		/* strdup: ucv_string_get pointers are not stable across the fork */
		if (ucv_type(a) != UC_STRING || !(args[i] = strdup(ucv_string_get(a)))) {
			last_errno = (ucv_type(a) != UC_STRING) ? EINVAL : ENOMEM;
			free_argv(args);

			return NULL;
		}
	}

	/* O_CLOEXEC on both pipe ends at creation: the child's dup2() below clears
	 * it on the duped stdio fds (dup2 never copies FD_CLOEXEC), and every other
	 * end vanishes on execvp — so no pipe fd can leak into the child, nor into
	 * any other process this module ever spawns. */
	if (pipe2(in, O_CLOEXEC) < 0) {
		last_errno = errno;
		free_argv(args);

		return NULL;
	}

	if (pipe2(out, O_CLOEXEC) < 0) {
		last_errno = errno;
		close(in[0]);
		close(in[1]);
		free_argv(args);

		return NULL;
	}

	pid = fork();

	if (pid < 0) {
		last_errno = errno;
		close(in[0]);
		close(in[1]);
		close(out[0]);
		close(out[1]);
		free_argv(args);

		return NULL;
	}

	if (pid == 0) {
		/* Own process group. The command we spawn is a SHELL PIPELINE, so the
		 * shell forks the real worker (e.g. lpac, which in turn runs curl) and
		 * signalling the shell alone would orphan it. A group of our own lets
		 * kill() below take the whole tree — and costs nothing else here, as
		 * the daemon has no job control to inherit. */
		setpgid(0, 0);

		/* The signal state the daemon runs with must not reach the command.
		 * uloop ignores SIGPIPE (SigIgn bit 13 on a running wwand, Chateau,
		 * 2026-12-05), and an ignored signal STAYS ignored across execve —
		 * only caught ones are reset (execve(2)). Inherited, it kept the
		 * shell and lpac alive after the bridge closed their stdout: each
		 * write failed with EPIPE and they ran on until the watchdog's kill().
		 * The mask is cleared for the same reason; sigaction, not signal(),
		 * because only it is async-signal-safe after fork. */
		{
			struct sigaction dfl = { .sa_handler = SIG_DFL };
			sigset_t none;

			sigemptyset(&dfl.sa_mask);
			sigaction(SIGPIPE, &dfl, NULL);
			sigemptyset(&none);
			sigprocmask(SIG_SETMASK, &none, NULL);
		}

		/* child: stdin <- in[0], stdout -> out[1], stderr inherited */
		if (dup2(in[0], STDIN_FILENO) < 0 ||
		    dup2(out[1], STDOUT_FILENO) < 0)
			_exit(127);
		close(in[0]);
		close(in[1]);
		close(out[0]);
		close(out[1]);
		execvp(args[0], args);
		_exit(127);
	}

	/* parent (pipe fds are already FD_CLOEXEC from pipe2) */

	/* also set the group from HERE: whichever side runs first wins, so a
	 * kill() right after spawn can never race the child's own setpgid() */
	setpgid(pid, pid);

	close(in[0]);
	close(out[1]);
	free_argv(args);

	fl = fcntl(out[0], F_GETFL, 0);
	fcntl(out[0], F_SETFL, (fl < 0 ? 0 : fl) | O_NONBLOCK);

	/* the write end is non-blocking too: a stalled child must never block the
	 * single-threaded uloop in write() */
	fl = fcntl(in[1], F_GETFL, 0);
	fcntl(in[1], F_SETFL, (fl < 0 ? 0 : fl) | O_NONBLOCK);

	t = calloc(1, sizeof(*t));

	if (!t) {
		last_errno = ENOMEM;
		close(out[0]);
		close(in[1]);
		/* nobody holds the pid anymore — terminate and reap the child so it
		 * neither runs on detached nor lingers as a zombie */
		kill(pid, SIGTERM);
		while (waitpid(pid, NULL, 0) < 0 && errno == EINTR)
			;

		return NULL;
	}

	t->fd = out[0];
	t->wfd = in[1];
	t->pid = pid;
	t->is_tty = false;

	return uc_resource_new(transport_type, t);
}

static uc_value_t *
qmit_open(uc_vm_t *vm, size_t nargs)
{
	uc_value_t *path = uc_fn_arg(0);

	if (ucv_type(path) != UC_STRING) {
		last_errno = EINVAL;

		return NULL;
	}

	return qmit_open_common(vm, ucv_string_get(path), false, 0);
}

static uc_value_t *
qmit_open_tty(uc_vm_t *vm, size_t nargs)
{
	uc_value_t *path = uc_fn_arg(0);
	uc_value_t *baud = uc_fn_arg(1);

	if (ucv_type(path) != UC_STRING ||
	    (baud && ucv_type(baud) != UC_INTEGER)) {
		last_errno = EINVAL;

		return NULL;
	}

	return qmit_open_common(vm, ucv_string_get(path), true,
	                        baud ? (int)ucv_int64_get(baud) : 0);
}

static uc_value_t *
qmit_read(uc_vm_t *vm, size_t nargs)
{
	wwand_io_t *t = qmit_this(vm);
	char buf[QMIT_READ_BUFSIZE];
	ssize_t r;

	last_errno = 0;

	if (!t || t->fd < 0) {
		last_errno = EBADF;

		return ucv_boolean_new(false);
	}

	do {
		r = read(t->fd, buf, sizeof(buf));
	} while (r < 0 && errno == EINTR);

	if (r > 0)
		return ucv_string_new_length(buf, (size_t)r);

	if (r < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
		return NULL;

	/* r == 0 (EOF) or hard error: device is gone */
	if (r < 0)
		last_errno = errno;

	return ucv_boolean_new(false);
}

static uc_value_t *
qmit_write(uc_vm_t *vm, size_t nargs)
{
	wwand_io_t *t = qmit_this(vm);
	uc_value_t *data = uc_fn_arg(0);
	const char *p;
	size_t len, off = 0;
	ssize_t w;
	int wfd;

	last_errno = 0;

	if (!t || ucv_type(data) != UC_STRING) {
		last_errno = (ucv_type(data) != UC_STRING) ? EINVAL : EBADF;

		return ucv_boolean_new(false);
	}

	/* spawn handles write to the child's stdin; devices write to their fd */
	wfd = (t->wfd >= 0) ? t->wfd : t->fd;

	if (wfd < 0) {
		last_errno = EBADF;

		return ucv_boolean_new(false);
	}

	p = ucv_string_get(data);
	len = ucv_string_length(data);

	while (off < len) {
		w = write(wfd, p + off, len - off);

		if (w < 0) {
			if (errno == EINTR)
				continue;

			last_errno = errno;

			if (errno == EAGAIN || errno == EWOULDBLOCK) {
				/* partial tty writes are resumable by the caller */
				if (off)
					break;

				/* nothing written, would block: null — "try again",
				 * distinct from false = hard error (mirrors read()). A
				 * hard EIO must not be retried forever as congestion. */
				return NULL;
			}

			return ucv_boolean_new(false);
		}

		off += (size_t)w;
	}

	return ucv_int64_new((int64_t)off);
}

static uc_value_t *
qmit_fileno(uc_vm_t *vm, size_t nargs)
{
	wwand_io_t *t = qmit_this(vm);

	if (!t || t->fd < 0)
		return NULL;

	return ucv_int64_new(t->fd);
}

static uc_value_t *
qmit_flush(uc_vm_t *vm, size_t nargs)
{
	wwand_io_t *t = qmit_this(vm);

	if (!t || t->fd < 0)
		return ucv_boolean_new(false);

	if (t->is_tty)
		tcflush(t->fd, TCIOFLUSH);

	return ucv_boolean_new(true);
}

static uc_value_t *
qmit_close(uc_vm_t *vm, size_t nargs)
{
	wwand_io_t *t = qmit_this(vm);
	int status = 0;

	if (t) {
		if (t->fd >= 0) {
			close(t->fd);
			t->fd = -1;
		}

		if (t->wfd >= 0) {
			close(t->wfd);
			t->wfd = -1;
		}

		/* spawn: reap the child WITHOUT blocking. close() runs on the single
		 * uloop; a blocking waitpid() would freeze the daemon (no status, no
		 * events) if the child closed stdout but lingers. WNOHANG only: if the
		 * child hasn't exited yet, uloop's SIGCHLD handler reaps it later
		 * (waitpid(-1)), so no zombie. The status is then UNKNOWN (also when
		 * that reaper already collected it, ECHILD) -> return null; callers
		 * needing the real code carry it in-band (esim_bridge's __EXIT marker). */
		if (t->pid > 0) {
			pid_t r;

			while ((r = waitpid(t->pid, &status, WNOHANG)) < 0 && errno == EINTR)
				;
			t->pid = -1;

			if (r <= 0)
				return NULL;

			return ucv_int64_new(WIFEXITED(status) ? WEXITSTATUS(status) : -1);
		}
	}

	return ucv_boolean_new(true);
}

static void
qmit_free(void *ptr)
{
	wwand_io_t *t = ptr;

	if (t) {
		if (t->fd >= 0)
			close(t->fd);

		if (t->wfd >= 0)
			close(t->wfd);

		/* a spawn handle GC'd without close(): try to reap, and signal only
		 * a pid that is still a child of ours. Probing with WNOHANG first
		 * matters twice: (a) if uloop's SIGCHLD handler already reaped it,
		 * the pid may be RECYCLED — a blind kill() would signal any process
		 * that got it; the probe rules out every process that is not our
		 * child, though not ANOTHER child of the daemon that got the same pid
		 * after a wrap (a later spawn, a uloop.process) — rare, not
		 * impossible; (b) a blocking waitpid() on an ignoring child would
		 * hang the single-threaded uloop. If it still runs after SIGTERM,
		 * uloop's global reaper collects it on exit — no zombie either way. */
		if (t->pid > 0) {
			int status;
			pid_t r;

			while ((r = waitpid(t->pid, &status, WNOHANG)) < 0 && errno == EINTR)
				;

			if (r == 0) {
				/* the group (see setpgid in spawn), so a shell's
				 * worker child goes down with it */
				if (kill(-t->pid, SIGTERM) < 0)
					kill(t->pid, SIGTERM);

				while (waitpid(t->pid, &status, WNOHANG) < 0 && errno == EINTR)
					;
			}
		}

		free(t);
	}
}

/*
 * h.kill([signal]) -> true when the child was signalled
 *
 * Terminate a still-running spawn child. close() deliberately does NOT do this
 * (it only closes the pipes and reaps without blocking), which is right for the
 * normal path where the child has already exited — but closing the pipes does
 * not stop a child that is blocked elsewhere: an lpac waiting on curl in a dead
 * TCP connection keeps running after an aborted run. Callers that abort a run
 * (a watchdog firing) must say so explicitly.
 *
 * The whole process GROUP is signalled (see setpgid() in spawn): the direct
 * child is a shell, and the worker it forked is the process that actually
 * hangs.
 *
 * Probed with WNOHANG first for the same reason as the destructor: once uloop's
 * SIGCHLD handler has reaped the child, the pid may be RECYCLED and a blind
 * kill() would hit whatever process got it. The probe excludes everything that
 * is not our child; a pid recycled onto ANOTHER child of the daemon still
 * passes it (see the destructor). r != 0 therefore means "already gone, nothing
 * to signal", not a failure to report.
 */
static uc_value_t *
qmit_kill(uc_vm_t *vm, size_t nargs)
{
	wwand_io_t *t = qmit_this(vm);
	uc_value_t *sig = uc_fn_arg(0);
	int s = (ucv_type(sig) == UC_INTEGER) ? (int)ucv_int64_get(sig) : SIGTERM;
	int status;
	pid_t r;

	last_errno = 0;

	if (!t || t->pid <= 0)
		return ucv_boolean_new(false);

	while ((r = waitpid(t->pid, &status, WNOHANG)) < 0 && errno == EINTR)
		;

	if (r != 0) {
		t->pid = -1;

		return ucv_boolean_new(false);
	}

	if (kill(-t->pid, s) < 0 && kill(t->pid, s) < 0) {
		last_errno = errno;

		return ucv_boolean_new(false);
	}

	return ucv_boolean_new(true);
}

/* ---- QRTR (AF_QIPCRTR) transport for QMI-over-QRTR (MHI/PCIe modems) --------
 *
 * A QMI-over-QRTR modem exposes each QMI service as its own QRTR endpoint
 * (node,port), reached with sendto()/recvfrom() carrying a struct sockaddr_qrtr:
 * there is no QMUX header and no CTL service (the socket itself is the client).
 * This C side is deliberately THIN — it opens the datagram socket and moves bytes
 * with explicit (node,port) addressing. Discovery (NEW_LOOKUP on QRTR_PORT_CTRL),
 * the CTL emulation and the QMUX<->SDU framing all live in ucode
 * (qmi_over_qrtr.uc), so the protocol iterates without rebuilding this .so.
 *
 *   let h = qmit.qrtr_open();
 *   h.qnode();                  // local node id (ctrl address is {this node, CTRL})
 *   h.qsend(node, port, sdu[, ms]);  // sendto -> true | null(EAGAIN, EINTR)
 *                                    //  | 'blocked' (ms elapsed) | false(err)
 *   let m = h.qread();          // recvfrom -> { data, node, port } | null | false
 *
 * The handle reuses the wwand.io resource type (fd-based fileno/close work as-is).
 */
static uc_value_t *
qmit_qrtr_open(uc_vm_t *vm, size_t nargs)
{
	wwand_io_t *t;
	int fd;

	last_errno = 0;

	fd = socket(AF_QIPCRTR, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);

	if (fd < 0) {
		last_errno = errno;

		return NULL;
	}

	t = calloc(1, sizeof(*t));

	if (!t) {
		last_errno = ENOMEM;
		close(fd);

		return NULL;
	}

	t->fd = fd;
	t->wfd = -1;
	t->pid = -1;
	t->is_tty = false;

	return uc_resource_new(transport_type, t);
}

/* local node id from getsockname — the control address is {this node, CTRL} */
static uc_value_t *
qmit_qnode(uc_vm_t *vm, size_t nargs)
{
	wwand_io_t *t = qmit_this(vm);
	struct sockaddr_qrtr sq;
	socklen_t sl = sizeof(sq);

	last_errno = 0;

	if (!t || t->fd < 0) {
		last_errno = EBADF;

		return NULL;
	}

	/* the socket auto-binds on first tx; force a bind now so qnode() is valid
	 * before any send (bind with node 0/port 0 lets the kernel assign) */
	if (getsockname(t->fd, (struct sockaddr *)&sq, &sl) < 0 || sq.sq_node == 0) {
		struct sockaddr_qrtr ba = { .sq_family = AF_QIPCRTR };

		(void)bind(t->fd, (struct sockaddr *)&ba, sizeof(ba));
		sl = sizeof(sq);

		if (getsockname(t->fd, (struct sockaddr *)&sq, &sl) < 0) {
			last_errno = errno;

			return NULL;
		}
	}

	return ucv_int64_new((int64_t)sq.sq_node);
}

/* A QRTR send CAN BLOCK, and SOCK_NONBLOCK does not stop it. The kernel
 * counts DATA packets per destination (node, port) and, at QRTR_TX_FLOW_HIGH
 * (10) unconfirmed, sleeps the sender until the remote answers with
 * RESUME_TX — wait_event_interruptible, which never looks at O_NONBLOCK or
 * MSG_DONTWAIT (net/qrtr/af_qrtr.c qrtr_tx_wait :288-291, qrtr_sendmsg :961,
 * linux 6.18.41). A modem service that stops answering therefore froze the
 * whole daemon inside sendto(): no uloop, no timers, no request timeout
 * (evidence: ddimension/wwand#61). And the counter belongs to the kernel's
 * node, not to the socket, so it outlives the daemon — only a modem or MHI
 * reset (endpoint gone, node freed) clears it.
 *
 * So the wait is bounded with a one-shot ITIMER_REAL: its SIGALRM, handled
 * without SA_RESTART, interrupts the wait, which drops the packet without
 * counting it (confirm_rx < 0 -> kfree_skb, qrtr_node_enqueue :344-348), and
 * the caller gets 'blocked'. EINTR is NOT retried: a SIGTERM that lands here
 * must reach uloop, whose handler (sa_flags 0, libubox uloop.c, 2026.07.08)
 * only sets a flag the loop acts on once we return — the retry this replaced
 * is why such a daemon ignored SIGTERM.
 *
 * The handler is installed ONCE and stays. Swapping it in and out per call
 * loses a race: an alarm that expires as sendto() returns is still pending
 * when the old action — SIG_DFL, which terminates — comes back. A no-op that
 * stays makes a late alarm harmless. That claims SIGALRM and ITIMER_REAL for
 * this module; nothing else in wwand, ucode or uloop uses either, and a timer
 * found armed is refused rather than stolen. */
#define QSEND_TIMEOUT_MS 500
#define QSEND_TIMEOUT_MAX_MS 60000

static volatile sig_atomic_t qsend_alarm;
static bool qsend_alarm_installed;

static void
qsend_alarm_handler(int sig)
{
	(void)sig;
	qsend_alarm = 1;
}

/* the bound for one send: false (errno set) when it cannot be had — and then
 * the send must not happen, or it is unbounded again */
static bool
qsend_arm(long ms)
{
	struct itimerval it = { 0 }, cur;

	if (!qsend_alarm_installed) {
		struct sigaction sa = { .sa_handler = qsend_alarm_handler };

		sigemptyset(&sa.sa_mask);
		sa.sa_flags = 0;

		if (sigaction(SIGALRM, &sa, NULL) < 0)
			return false;

		qsend_alarm_installed = true;
	}

	if (getitimer(ITIMER_REAL, &cur) < 0)
		return false;

	if (cur.it_value.tv_sec || cur.it_value.tv_usec) {
		errno = EBUSY;

		return false;
	}

	it.it_value.tv_sec = ms / 1000;
	it.it_value.tv_usec = (ms % 1000) * 1000;
	qsend_alarm = 0;

	return setitimer(ITIMER_REAL, &it, NULL) == 0;
}

static uc_value_t *
qmit_qsend(uc_vm_t *vm, size_t nargs)
{
	wwand_io_t *t = qmit_this(vm);
	uc_value_t *node = uc_fn_arg(0);
	uc_value_t *port = uc_fn_arg(1);
	uc_value_t *data = uc_fn_arg(2);
	uc_value_t *tmo = uc_fn_arg(3);
	struct sockaddr_qrtr sq = { .sq_family = AF_QIPCRTR };
	struct itimerval off = { 0 };
	long ms = QSEND_TIMEOUT_MS;
	const char *p;
	size_t len;
	ssize_t w;
	int e;

	last_errno = 0;

	if (!t || t->fd < 0 || ucv_type(node) != UC_INTEGER ||
	    ucv_type(port) != UC_INTEGER || ucv_type(data) != UC_STRING) {
		last_errno = EINVAL;

		return ucv_boolean_new(false);
	}

	if (ucv_type(tmo) == UC_INTEGER) {
		int64_t want = ucv_int64_get(tmo);

		if (want <= 0 || want > QSEND_TIMEOUT_MAX_MS) {
			last_errno = EINVAL;

			return ucv_boolean_new(false);
		}

		ms = (long)want;
	}

	sq.sq_node = (uint32_t)ucv_int64_get(node);
	sq.sq_port = (uint32_t)ucv_int64_get(port);
	p = ucv_string_get(data);
	len = ucv_string_length(data);

	if (!qsend_arm(ms)) {
		last_errno = errno;

		return ucv_boolean_new(false);
	}

	w = sendto(t->fd, p, len, 0, (struct sockaddr *)&sq, sizeof(sq));
	e = errno;

	setitimer(ITIMER_REAL, &off, NULL);

	if (w == (ssize_t)len)
		return ucv_boolean_new(true);

	if (w < 0 && e == EINTR) {
		if (qsend_alarm) {
			last_errno = ETIMEDOUT;

			return ucv_string_new("blocked");
		}

		/* another signal (SIGTERM): not sent; let uloop see it */
		last_errno = EINTR;

		return NULL;
	}

	if (w < 0 && (e == EAGAIN || e == EWOULDBLOCK))
		return NULL;

	if (w < 0)
		last_errno = e;

	return ucv_boolean_new(false);
}

static uc_value_t *
qmit_qread(uc_vm_t *vm, size_t nargs)
{
	wwand_io_t *t = qmit_this(vm);
	char buf[QMIT_READ_BUFSIZE];
	struct sockaddr_qrtr sq;
	socklen_t sl = sizeof(sq);
	ssize_t r;
	uc_value_t *o;

	last_errno = 0;

	if (!t || t->fd < 0) {
		last_errno = EBADF;

		return ucv_boolean_new(false);
	}

	do {
		r = recvfrom(t->fd, buf, sizeof(buf), 0, (struct sockaddr *)&sq, &sl);
	} while (r < 0 && errno == EINTR);

	if (r < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
		return NULL;

	if (r < 0) {
		last_errno = errno;

		return ucv_boolean_new(false);
	}

	/* r == 0 is a valid empty QRTR datagram (e.g. a bare control ack), NOT EOF —
	 * return it as empty data with its address, never as false (device-gone) */
	o = ucv_object_new(vm);
	ucv_object_add(o, "data", ucv_string_new_length(buf, (size_t)r));
	ucv_object_add(o, "node", ucv_int64_new((int64_t)sq.sq_node));
	ucv_object_add(o, "port", ucv_int64_new((int64_t)sq.sq_port));

	return o;
}

/*
 * h.qdiscover([timeout_ms]) -> [ { service, instance, node, port }, ... ]
 *
 * One-shot QRTR service discovery, done synchronously (blocking, bounded) so the
 * hub has the full service->address map before it returns from create() — the QMI
 * backend issues ALLOCATE_CID for a service the instant the channel is up, and
 * that needs the service's (node,port). Sends a NEW_LOOKUP for all services to the
 * control port and collects NEW_SERVER replies until the empty end-of-list
 * sentinel or the deadline (the kernel name server answers, net/qrtr/ns.c, so no
 * userspace qrtr-ns is required). Fast in practice — the sentinel arrives in tens
 * of ms — with the timeout only a cap.
 */
static uc_value_t *
qmit_qdiscover(uc_vm_t *vm, size_t nargs)
{
	wwand_io_t *t = qmit_this(vm);
	uc_value_t *to = uc_fn_arg(0);
	int timeout_ms = (ucv_type(to) == UC_INTEGER) ? (int)ucv_int64_get(to) : 2000;
	struct sockaddr_qrtr me = { 0 }, ctrl = { .sq_family = AF_QIPCRTR };
	socklen_t sl = sizeof(me);
	struct qrtr_ctrl_pkt lk = { 0 };
	struct timeval start, now;
	uc_value_t *arr;

	last_errno = 0;

	if (!t || t->fd < 0) {
		last_errno = EBADF;

		return NULL;
	}

	if (getsockname(t->fd, (struct sockaddr *)&me, &sl) < 0 || me.sq_node == 0) {
		struct sockaddr_qrtr ba = { .sq_family = AF_QIPCRTR };

		(void)bind(t->fd, (struct sockaddr *)&ba, sizeof(ba));
		sl = sizeof(me);
		getsockname(t->fd, (struct sockaddr *)&me, &sl);
	}

	/* control packets are little-endian on the wire (net/qrtr/ns.c uses
	 * cpu_to_le32 throughout, linux 6.18.41) — host order would send a
	 * byte-swapped lookup and never recognise a reply on a big-endian target */
	lk.cmd = htole32(QRTR_TYPE_NEW_LOOKUP);   /* service 0 / instance 0 = every server */
	ctrl.sq_node = me.sq_node;
	ctrl.sq_port = QRTR_PORT_CTRL;

	if (sendto(t->fd, &lk, sizeof(lk), 0, (struct sockaddr *)&ctrl, sizeof(ctrl)) < 0) {
		last_errno = errno;

		return NULL;
	}

	arr = ucv_array_new(vm);
	gettimeofday(&start, NULL);

	for (;;) {
		int elapsed, left, pr;
		struct pollfd p = { .fd = t->fd, .events = POLLIN };
		struct qrtr_ctrl_pkt pkt;
		struct sockaddr_qrtr from;
		socklen_t fl = sizeof(from);
		ssize_t r;
		uc_value_t *o;

		gettimeofday(&now, NULL);
		elapsed = (int)((now.tv_sec - start.tv_sec) * 1000 +
		                (now.tv_usec - start.tv_usec) / 1000);
		left = timeout_ms - elapsed;

		if (left <= 0)
			break;

		pr = poll(&p, 1, left);

		if (pr <= 0)
			break;

		r = recvfrom(t->fd, &pkt, sizeof(pkt), 0, (struct sockaddr *)&from, &fl);

		/* only whole packets from the name server: the socket is the one the
		 * QMI services will answer on, and a shorter datagram would leave the
		 * server fields below as whatever the stack held. The name server
		 * sends the full struct, the end-of-list sentinel included, from a
		 * socket bound to QRTR_PORT_CTRL (net/qrtr/ns.c
		 * service_announce_new :147,159 and qrtr_ns_init :771-774, linux
		 * 6.18.55). */
		if (r < (ssize_t)sizeof(pkt) || from.sq_port != QRTR_PORT_CTRL)
			continue;

		if (le32toh(pkt.cmd) != QRTR_TYPE_NEW_SERVER)
			continue;

		/* empty NEW_SERVER = end of the lookup list */
		if (!pkt.server.service && !pkt.server.node && !pkt.server.port)
			break;

		o = ucv_object_new(vm);
		ucv_object_add(o, "service",  ucv_int64_new(le32toh(pkt.server.service)));
		ucv_object_add(o, "instance", ucv_int64_new(le32toh(pkt.server.instance)));
		ucv_object_add(o, "node",     ucv_int64_new(le32toh(pkt.server.node)));
		ucv_object_add(o, "port",     ucv_int64_new(le32toh(pkt.server.port)));
		ucv_array_push(arr, o);
	}

	return arr;
}

static const uc_function_list_t transport_fns[] = {
	{ "read",   qmit_read },
	{ "write",  qmit_write },
	{ "fileno", qmit_fileno },
	{ "flush",  qmit_flush },
	{ "close",  qmit_close },
	{ "kill",   qmit_kill },
	{ "qsend",     qmit_qsend },
	{ "qread",     qmit_qread },
	{ "qnode",     qmit_qnode },
	{ "qdiscover", qmit_qdiscover },
};

/*
 * rmnet link creation with IFLA_RMNET_FLAGS (deaggregation, MAPv5 checksum
 * offload). The generic ucode rtnl module cannot encode this attribute, so
 * it lives here as a small raw-netlink helper.
 *
 *   qmit.rmnet_add("wwan0m1", "wwan0", 1, flags)
 *     flags: RMNET_FLAGS_* bitmask (e.g. 0x01 deagg, 0x31 deagg+cksum v5)
 */

#ifndef IFLA_RMNET_MAX
enum {
	IFLA_RMNET_UNSPEC,
	IFLA_RMNET_MUX_ID,
	IFLA_RMNET_FLAGS,
	__IFLA_RMNET_MAX,
};

struct ifla_rmnet_flags {
	uint32_t flags;
	uint32_t mask;
};
#endif

/* The request buffers are `struct { struct nlmsghdr nlh; struct ifinfomsg ifi;
 * char buf[512]; } req`, and the helpers below write attributes past the
 * header. Handed `&req.nlh`, GCC sizes the destination by that 16-byte member
 * and reports every attribute as -Wstringop-overflow, though maxlen is checked
 * against the whole buffer. Handed the buffer itself (nlh is its first member,
 * so the address is the same), the object it sizes is the real one. */
#define REQ_NLH(r) ((struct nlmsghdr *)(void *)&(r))

static struct rtattr *
nla_begin(struct nlmsghdr *nlh, size_t maxlen, unsigned short type)
{
	struct rtattr *rta = (struct rtattr *)((char *)nlh + NLMSG_ALIGN(nlh->nlmsg_len));

	if (NLMSG_ALIGN(nlh->nlmsg_len) + RTA_LENGTH(0) > maxlen)
		return NULL;

	rta->rta_type = type;
	rta->rta_len = RTA_LENGTH(0);
	nlh->nlmsg_len = NLMSG_ALIGN(nlh->nlmsg_len) + RTA_LENGTH(0);

	return rta;
}

static void
nla_end(struct nlmsghdr *nlh, struct rtattr *rta)
{
	rta->rta_len = (char *)nlh + NLMSG_ALIGN(nlh->nlmsg_len) - (char *)rta;
}

static bool
nla_put(struct nlmsghdr *nlh, size_t maxlen, unsigned short type,
        const void *data, size_t len)
{
	struct rtattr *rta = nla_begin(nlh, maxlen, type);

	if (!rta || NLMSG_ALIGN(nlh->nlmsg_len) + RTA_ALIGN(len) > maxlen)
		return false;

	rta->rta_len = RTA_LENGTH(len);
	memcpy(RTA_DATA(rta), data, len);
	nlh->nlmsg_len = NLMSG_ALIGN(nlh->nlmsg_len) + RTA_ALIGN(len);

	return true;
}

/* recv a netlink reply, retrying on EINTR (plain recv() here would miss the
 * ACK on a signal and the caller would misreport the operation). A receive
 * timeout guards the single-threaded uloop: the kernel answers these requests
 * synchronously, but a driver/rmnet in a bad state could otherwise leave the
 * daemon blocked in recv() forever (no status, no events). On timeout recv
 * returns EAGAIN and the caller sees a short read -> clean failure. */
static ssize_t
nl_recv(int fd, void *buf, size_t len)
{
	struct timeval tv = { .tv_sec = 2, .tv_usec = 0 };
	ssize_t r;

	setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

	do {
		r = recv(fd, buf, len, 0);
	} while (r < 0 && errno == EINTR);

	return r;
}

static uc_value_t *
qmit_rmnet_add(uc_vm_t *vm, size_t nargs)
{
	uc_value_t *name = uc_fn_arg(0);
	uc_value_t *parent = uc_fn_arg(1);
	uc_value_t *mux_id = uc_fn_arg(2);
	uc_value_t *flags = uc_fn_arg(3);

	struct {
		struct nlmsghdr nlh;
		struct ifinfomsg ifi;
		char buf[512];
	} req;

	struct rtattr *linkinfo, *infodata;
	struct ifla_rmnet_flags rf;
	struct sockaddr_nl sa = { .nl_family = AF_NETLINK };
	unsigned int parent_idx;
	uint16_t mux;
	/* union: guarantees nlmsghdr alignment of the recv buffer (a plain char
	 * array is unaligned-cast UB and traps into the kernel fixup on mips) */
	union { char b[1024]; struct nlmsghdr h; } resp;
	ssize_t rlen;
	int fd, err;

	last_errno = 0;

	if (ucv_type(name) != UC_STRING || ucv_type(parent) != UC_STRING ||
	    ucv_type(mux_id) != UC_INTEGER) {
		last_errno = EINVAL;

		return ucv_boolean_new(false);
	}

	/* IFLA_RMNET_MUX_ID is a u16 on the wire but a QMAP channel is 8 bit:
	 * the kernel rejects > RMNET_MAX_LOGICAL_EP - 1 (254) with -ERANGE.
	 * Refuse out-of-range here rather than let the cast below wrap it —
	 * 65537 would otherwise become a perfectly valid-looking channel 1 and
	 * silently collide with whatever really uses channel 1. */
	if (ucv_int64_get(mux_id) < 0 || ucv_int64_get(mux_id) > 254) {
		last_errno = ERANGE;

		return ucv_boolean_new(false);
	}

	parent_idx = if_nametoindex(ucv_string_get(parent));

	if (!parent_idx) {
		last_errno = ENODEV;

		return ucv_boolean_new(false);
	}

	memset(&req, 0, sizeof(req));
	req.nlh.nlmsg_len = NLMSG_LENGTH(sizeof(struct ifinfomsg));
	req.nlh.nlmsg_type = RTM_NEWLINK;
	req.nlh.nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK | NLM_F_CREATE | NLM_F_EXCL;
	req.nlh.nlmsg_seq = 1;
	req.ifi.ifi_family = AF_UNSPEC;

	if (!nla_put(REQ_NLH(req), sizeof(req), IFLA_IFNAME,
	             ucv_string_get(name), ucv_string_length(name) + 1) ||
	    !nla_put(REQ_NLH(req), sizeof(req), IFLA_LINK, &parent_idx, sizeof(parent_idx))) {
		last_errno = EMSGSIZE;

		return ucv_boolean_new(false);
	}

	/* every nla_* checked: a long ifname can fill the tail so that a later
	 * nla_begin returns NULL — nla_end would then deref it */
	linkinfo = nla_begin(REQ_NLH(req), sizeof(req), IFLA_LINKINFO);

	if (!linkinfo ||
	    !nla_put(REQ_NLH(req), sizeof(req), IFLA_INFO_KIND, "rmnet", 6)) {
		last_errno = EMSGSIZE;

		return ucv_boolean_new(false);
	}

	infodata = nla_begin(REQ_NLH(req), sizeof(req), IFLA_INFO_DATA);

	mux = (uint16_t)ucv_int64_get(mux_id);

	if (!infodata ||
	    !nla_put(REQ_NLH(req), sizeof(req), IFLA_RMNET_MUX_ID, &mux, sizeof(mux))) {
		last_errno = EMSGSIZE;

		return ucv_boolean_new(false);
	}

	if (flags && ucv_type(flags) == UC_INTEGER && ucv_int64_get(flags) > 0) {
		rf.flags = (uint32_t)ucv_int64_get(flags);
		rf.mask = rf.flags;

		if (!nla_put(REQ_NLH(req), sizeof(req), IFLA_RMNET_FLAGS, &rf, sizeof(rf))) {
			last_errno = EMSGSIZE;

			return ucv_boolean_new(false);
		}
	}

	nla_end(REQ_NLH(req), infodata);
	nla_end(REQ_NLH(req), linkinfo);

	fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE);

	if (fd < 0) {
		last_errno = errno;

		return ucv_boolean_new(false);
	}

	if (sendto(fd, &req, req.nlh.nlmsg_len, 0,
	           (struct sockaddr *)&sa, sizeof(sa)) < 0) {
		last_errno = errno;
		close(fd);

		return ucv_boolean_new(false);
	}

	rlen = nl_recv(fd, resp.b, sizeof(resp.b));
	close(fd);

	/* NLM_F_ACK guarantees an nlmsgerr reply — a missed/short read must NOT
	 * be reported as success (the caller would believe the link exists) */
	if (rlen < (ssize_t)NLMSG_LENGTH(sizeof(struct nlmsgerr)) ||
	    resp.h.nlmsg_len > (size_t)rlen ||
	    resp.h.nlmsg_type != NLMSG_ERROR) {
		last_errno = EIO;

		return ucv_boolean_new(false);
	}

	err = ((struct nlmsgerr *)NLMSG_DATA(&resp.h))->error;

	if (err != 0) {
		last_errno = -err;

		return ucv_boolean_new(false);
	}

	return ucv_boolean_new(true);
}

/*
 * rmnet_flags_set(name, mux_id, flags, mask): re-assert IFLA_RMNET_FLAGS on an EXISTING rmnet
 * link — an RTM_NEWLINK *changelink* (no NLM_F_CREATE, addressed by ifi_index),
 * so an adopted child ends up with the format the CURRENT negotiation asked for.
 *
 * Why this has to exist. The flags are not a property of the child but of its
 * PARENT: the kernel keeps one `port->data_format` per real_dev, and
 * rmnet_changelink() simply ASSIGNS `flags->flags & flags->mask` to it. A daemon
 * restart adopts children left over from an earlier run, so without this call the
 * port keeps whatever QMAP version THAT run negotiated. Raising v1 -> v5 then
 * leaves rmnet decoding v1 headers while the modem sends v5, and every downlink
 * frame is dropped — the field symptom is tx climbing while rx stays at 0, with
 * only an `ip link del` of the child clearing it.
 *
 * Deliberately separate from rmnet_add() rather than a mode of it: create and
 * change are different netlink operations (IFLA_IFNAME + IFLA_LINK vs an
 * ifi_index), and the create path is the one that must not regress.
 * The MAP id has to be passed even though nothing about it changes: the kernel
 * runs rmnet_rtnl_validate() on a change as well as on a create, and that
 * function rejects a message without IFLA_RMNET_MUX_ID outright ("MUX ID not
 * specified", -EINVAL) — the flags are never reached. rmnet_changelink() then
 * re-hashes the endpoint into the bucket it already occupies, which is a no-op
 * as long as the caller passes the id the link CURRENTLY has. Pass the kernel's
 * own value (rmnet_mux_id), never the config's: on the adopt path they can
 * disagree, and this call must not silently remap a live channel.
 * The mask is the caller's, not `flags` itself, because the kernel does NOT
 * assign the value — rmnet_changelink() applies it masked:
 *   port->data_format &= ~flags->mask;
 *   port->data_format |= flags->flags & flags->mask;
 * With mask == flags a downgrade therefore leaves the previous version's bits
 * standing (v5 -> v1 keeps the v5 checksum bits and the port keeps misparsing),
 * which is precisely the failure this function exists to repair. Which bits are
 * "ours" is policy, so it lives with rmnet_flags() in netlink.uc rather than
 * being hardcoded here.
 *   qmit.rmnet_flags_set("wwan0m1", 1, 0x31, 0x3d)  ->  true | false
 */
static uc_value_t *
qmit_rmnet_flags_set(uc_vm_t *vm, size_t nargs)
{
	uc_value_t *name = uc_fn_arg(0);
	uc_value_t *mux_id = uc_fn_arg(1);
	uc_value_t *flags = uc_fn_arg(2);
	uc_value_t *mask = uc_fn_arg(3);

	struct {
		struct nlmsghdr nlh;
		struct ifinfomsg ifi;
		char buf[256];
	} req;

	uint16_t mux;

	struct rtattr *linkinfo, *infodata;
	struct ifla_rmnet_flags rf;
	struct sockaddr_nl sa = { .nl_family = AF_NETLINK };
	unsigned int idx;
	/* union: nlmsghdr alignment for the recv buffer (see rmnet_add) */
	union { char b[1024]; struct nlmsghdr h; } resp;
	ssize_t rlen;
	int fd, err;

	last_errno = 0;

	if (ucv_type(name) != UC_STRING || ucv_type(mux_id) != UC_INTEGER ||
	    ucv_type(flags) != UC_INTEGER || ucv_type(mask) != UC_INTEGER ||
	    ucv_int64_get(flags) < 0 || ucv_int64_get(flags) > 0xFFFFFFFF ||
	    ucv_int64_get(mask) < 0 || ucv_int64_get(mask) > 0xFFFFFFFF) {
		last_errno = EINVAL;

		return ucv_boolean_new(false);
	}

	/* same range the kernel enforces (RMNET_MAX_LOGICAL_EP - 1); see rmnet_add */
	if (ucv_int64_get(mux_id) < 0 || ucv_int64_get(mux_id) > 254) {
		last_errno = ERANGE;

		return ucv_boolean_new(false);
	}

	idx = if_nametoindex(ucv_string_get(name));

	if (!idx) {
		last_errno = ENODEV;

		return ucv_boolean_new(false);
	}

	memset(&req, 0, sizeof(req));
	req.nlh.nlmsg_len = NLMSG_LENGTH(sizeof(struct ifinfomsg));
	req.nlh.nlmsg_type = RTM_NEWLINK;
	/* no CREATE, no EXCL: this must fail rather than conjure a link */
	req.nlh.nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK;
	req.nlh.nlmsg_seq = 1;
	req.ifi.ifi_family = AF_UNSPEC;
	req.ifi.ifi_index = (int)idx;

	linkinfo = nla_begin(REQ_NLH(req), sizeof(req), IFLA_LINKINFO);

	/* every nla_* checked — a full tail makes a later nla_begin return NULL */
	if (!linkinfo ||
	    !nla_put(REQ_NLH(req), sizeof(req), IFLA_INFO_KIND, "rmnet", 6)) {
		last_errno = EMSGSIZE;

		return ucv_boolean_new(false);
	}

	infodata = nla_begin(REQ_NLH(req), sizeof(req), IFLA_INFO_DATA);

	/* The kernel stores `flags & mask`, so mask == flags yields exactly the
	 * requested set — including clearing a bit the previous negotiation left
	 * standing, because this is an assignment and not a read-modify-write.
	 * The MAP id rides along only to satisfy the kernel's validate (see above);
	 * it is the one the link already has, so it changes nothing. */
	rf.flags = (uint32_t)ucv_int64_get(flags);
	rf.mask = (uint32_t)ucv_int64_get(mask);
	mux = (uint16_t)ucv_int64_get(mux_id);

	if (!infodata ||
	    !nla_put(REQ_NLH(req), sizeof(req), IFLA_RMNET_MUX_ID, &mux, sizeof(mux)) ||
	    !nla_put(REQ_NLH(req), sizeof(req), IFLA_RMNET_FLAGS, &rf, sizeof(rf))) {
		last_errno = EMSGSIZE;

		return ucv_boolean_new(false);
	}

	nla_end(REQ_NLH(req), infodata);
	nla_end(REQ_NLH(req), linkinfo);

	fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE);

	if (fd < 0) {
		last_errno = errno;

		return ucv_boolean_new(false);
	}

	if (sendto(fd, &req, req.nlh.nlmsg_len, 0,
	           (struct sockaddr *)&sa, sizeof(sa)) < 0) {
		last_errno = errno;
		close(fd);

		return ucv_boolean_new(false);
	}

	rlen = nl_recv(fd, resp.b, sizeof(resp.b));
	close(fd);

	/* NLM_F_ACK guarantees an nlmsgerr reply — a missed/short read must NOT
	 * be reported as success (see rmnet_add) */
	if (rlen < (ssize_t)NLMSG_LENGTH(sizeof(struct nlmsgerr)) ||
	    resp.h.nlmsg_len > (size_t)rlen ||
	    resp.h.nlmsg_type != NLMSG_ERROR) {
		last_errno = EIO;

		return ucv_boolean_new(false);
	}

	err = ((struct nlmsgerr *)NLMSG_DATA(&resp.h))->error;

	if (err != 0) {
		last_errno = -err;

		return ucv_boolean_new(false);
	}

	return ucv_boolean_new(true);
}

/* find the first rtattr of `type` within [buf, buf+len); NULL if absent */
static struct rtattr *
rta_find(void *buf, size_t len, unsigned short type)
{
	struct rtattr *rta = buf;

	for (; RTA_OK(rta, len); rta = RTA_NEXT(rta, len))
		if (rta->rta_type == type)
			return rta;

	return NULL;
}

/*
 * rmnet_mux_id(name): read the QMAP MAP id (IFLA_RMNET_MUX_ID) of an existing
 * rmnet link straight from the kernel — the authoritative value on a daemon
 * restart (adopt), where the config id may be stale. Returns the id (number) or
 * null (link absent, not an rmnet link, or no mux id). qmi_wwan's qmimux has no
 * such attribute, so that backend keeps its daemon-remembered mapping instead.
 *   qmit.rmnet_mux_id("wwan0m1")  ->  1 | null
 */
static uc_value_t *
qmit_rmnet_mux_id(uc_vm_t *vm, size_t nargs)
{
	uc_value_t *name = uc_fn_arg(0);
	struct {
		struct nlmsghdr nlh;
		struct ifinfomsg ifi;
	} req;
	struct sockaddr_nl sa = { .nl_family = AF_NETLINK };
	struct rtattr *linkinfo, *kind, *infodata, *muxa;
	struct nlmsghdr *rh;
	unsigned int idx;
	/* a single-link RTM_GETLINK reply (stats64, AF_SPEC, alt-names, ...) can
	 * exceed 2 KB on current kernels — size generously; union for alignment */
	union { char b[16384]; struct nlmsghdr h; } resp;
	void *attrs;
	size_t alen;
	ssize_t rlen;
	int fd;

	last_errno = 0;

	if (ucv_type(name) != UC_STRING) {
		last_errno = EINVAL;

		return NULL;
	}

	idx = if_nametoindex(ucv_string_get(name));

	if (!idx) {
		last_errno = ENODEV;

		return NULL;
	}

	memset(&req, 0, sizeof(req));
	req.nlh.nlmsg_len = NLMSG_LENGTH(sizeof(struct ifinfomsg));
	req.nlh.nlmsg_type = RTM_GETLINK;
	req.nlh.nlmsg_flags = NLM_F_REQUEST;
	req.nlh.nlmsg_seq = 1;
	req.ifi.ifi_family = AF_UNSPEC;
	req.ifi.ifi_index = idx;

	fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE);

	if (fd < 0) {
		last_errno = errno;

		return NULL;
	}

	if (sendto(fd, &req, req.nlh.nlmsg_len, 0,
	           (struct sockaddr *)&sa, sizeof(sa)) < 0) {
		last_errno = errno;
		close(fd);

		return NULL;
	}

	rlen = nl_recv(fd, resp.b, sizeof(resp.b));
	close(fd);

	if (rlen < (ssize_t)NLMSG_LENGTH(sizeof(struct ifinfomsg))) {
		last_errno = EIO;

		return NULL;
	}

	rh = &resp.h;

	/* a truncated datagram keeps the FULL length in nlmsg_len — walking that
	 * far would read past the buffer (OOB) */
	if (rh->nlmsg_len > (size_t)rlen) {
		last_errno = EMSGSIZE;

		return NULL;
	}

	if (rh->nlmsg_type == NLMSG_ERROR) {
		int e = ((struct nlmsgerr *)NLMSG_DATA(rh))->error;

		last_errno = e ? -e : EIO;

		return NULL;
	}

	if (rh->nlmsg_type != RTM_NEWLINK)
		return NULL;

	attrs = (char *)NLMSG_DATA(rh) + NLMSG_ALIGN(sizeof(struct ifinfomsg));
	alen = rh->nlmsg_len - NLMSG_LENGTH(sizeof(struct ifinfomsg));

	linkinfo = rta_find(attrs, alen, IFLA_LINKINFO);

	if (!linkinfo)
		return NULL;

	kind = rta_find(RTA_DATA(linkinfo), RTA_PAYLOAD(linkinfo), IFLA_INFO_KIND);

	if (!kind || strcmp((char *)RTA_DATA(kind), "rmnet") != 0)
		return NULL;   /* not an rmnet link */

	infodata = rta_find(RTA_DATA(linkinfo), RTA_PAYLOAD(linkinfo), IFLA_INFO_DATA);

	if (!infodata)
		return NULL;

	muxa = rta_find(RTA_DATA(infodata), RTA_PAYLOAD(infodata), IFLA_RMNET_MUX_ID);

	if (!muxa || RTA_PAYLOAD(muxa) < sizeof(uint16_t))
		return NULL;

	return ucv_int64_new(*(uint16_t *)RTA_DATA(muxa));
}

/*
 * wwan_info(name): what the kernel says about a wwan-framework link —
 * { link_id, parentdev } — or null for any other netdev (or none at all).
 * The `wwan` datapath identifies links by this rather than by name or
 * ifindex order: the link id is the session, id 0 is the framework's
 * default link, and mtk_t7xx overwrites its per-id slot when a second link
 * takes an id already in use (t7xx_ccmni_wwan_newlink, t7xx_netdev.c:297-303,
 * linux 6.18.55), so an id must be known to be free before it is created.
 * IFLA_PARENT_DEV_NAME is the parent device's name on every netdev that has
 * one (rtnl_fill_ifinfo, rtnetlink.c:2191-2193), IFLA_WWAN_LINK_ID the link's
 * id (wwan_rtnl_fill_info, wwan_core.c:1033-1037).
 */
static uc_value_t *
qmit_wwan_info(uc_vm_t *vm, size_t nargs)
{
	uc_value_t *name = uc_fn_arg(0);
	struct {
		struct nlmsghdr nlh;
		struct ifinfomsg ifi;
	} req;
	struct sockaddr_nl sa = { .nl_family = AF_NETLINK };
	struct rtattr *linkinfo, *kind, *infodata, *ida, *pdev;
	struct nlmsghdr *rh;
	unsigned int idx;
	/* sized like rmnet_mux_id's reply buffer; union for alignment */
	union { char b[16384]; struct nlmsghdr h; } resp;
	char parent[IFNAMSIZ * 4];
	uc_value_t *obj;
	void *attrs;
	size_t alen, plen;
	ssize_t rlen;
	int fd;

	last_errno = 0;

	if (ucv_type(name) != UC_STRING) {
		last_errno = EINVAL;

		return NULL;
	}

	idx = if_nametoindex(ucv_string_get(name));

	if (!idx) {
		last_errno = ENODEV;

		return NULL;
	}

	memset(&req, 0, sizeof(req));
	req.nlh.nlmsg_len = NLMSG_LENGTH(sizeof(struct ifinfomsg));
	req.nlh.nlmsg_type = RTM_GETLINK;
	req.nlh.nlmsg_flags = NLM_F_REQUEST;
	req.nlh.nlmsg_seq = 1;
	req.ifi.ifi_family = AF_UNSPEC;
	req.ifi.ifi_index = idx;

	fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE);

	if (fd < 0) {
		last_errno = errno;

		return NULL;
	}

	if (sendto(fd, &req, req.nlh.nlmsg_len, 0,
	           (struct sockaddr *)&sa, sizeof(sa)) < 0) {
		last_errno = errno;
		close(fd);

		return NULL;
	}

	rlen = nl_recv(fd, resp.b, sizeof(resp.b));
	close(fd);

	if (rlen < (ssize_t)NLMSG_LENGTH(sizeof(struct ifinfomsg))) {
		last_errno = EIO;

		return NULL;
	}

	rh = &resp.h;

	/* a truncated datagram keeps the FULL length (see rmnet_mux_id) */
	if (rh->nlmsg_len > (size_t)rlen) {
		last_errno = EMSGSIZE;

		return NULL;
	}

	if (rh->nlmsg_type == NLMSG_ERROR) {
		int e = ((struct nlmsgerr *)NLMSG_DATA(rh))->error;

		last_errno = e ? -e : EIO;

		return NULL;
	}

	if (rh->nlmsg_type != RTM_NEWLINK)
		return NULL;

	attrs = (char *)NLMSG_DATA(rh) + NLMSG_ALIGN(sizeof(struct ifinfomsg));
	alen = rh->nlmsg_len - NLMSG_LENGTH(sizeof(struct ifinfomsg));

	linkinfo = rta_find(attrs, alen, IFLA_LINKINFO);

	if (!linkinfo)
		return NULL;

	kind = rta_find(RTA_DATA(linkinfo), RTA_PAYLOAD(linkinfo), IFLA_INFO_KIND);

	/* "wwan" plus its NUL, compared within the attribute's own payload */
	if (!kind || RTA_PAYLOAD(kind) < 5 ||
	    memcmp(RTA_DATA(kind), "wwan", 5) != 0)
		return NULL;

	infodata = rta_find(RTA_DATA(linkinfo), RTA_PAYLOAD(linkinfo), IFLA_INFO_DATA);
	ida = infodata ? rta_find(RTA_DATA(infodata), RTA_PAYLOAD(infodata), IFLA_WWAN_LINK_ID) : NULL;

	if (!ida || RTA_PAYLOAD(ida) < sizeof(uint32_t))
		return NULL;

	obj = ucv_object_new(vm);
	ucv_object_add(obj, "link_id", ucv_int64_new(*(uint32_t *)RTA_DATA(ida)));

	pdev = rta_find(attrs, alen, IFLA_PARENT_DEV_NAME);

	if (pdev && RTA_PAYLOAD(pdev) > 0) {
		/* NLA_NUL_STRING, but never trusted to be terminated here */
		plen = RTA_PAYLOAD(pdev);

		if (plen > sizeof(parent) - 1)
			plen = sizeof(parent) - 1;

		memcpy(parent, RTA_DATA(pdev), plen);
		parent[plen] = 0;
		ucv_object_add(obj, "parentdev", ucv_string_new(parent));
	}

	return obj;
}

/*
 * ethtool-netlink (genl) constants for the TX aggregation coalesce params.
 * Defined locally (stable UAPI values) so the build never depends on the host
 * carrying a recent linux/ethtool_netlink.h.
 */
#define WW_ETHTOOL_GENL_NAME                     "ethtool"
#define WW_ETHTOOL_GENL_VERSION                  1
/* ethtool_message_types: ...CHANNELS_SET=18, COALESCE_GET=19, COALESCE_SET=20,
 * PAUSE_GET=21. This was 21 — i.e. every uplink-aggregation request was sent
 * as PAUSE_GET carrying coalesce attributes, which the kernel answers with
 * EINVAL. Host-side UL QMAP aggregation therefore never actually engaged on
 * any transport; the log line said "unavailable, kernel default kept" and was
 * taken at face value. Verified against
 * include/uapi/linux/ethtool_netlink_generated.h (6.18). */
#define WW_ETHTOOL_MSG_COALESCE_SET              20
#define WW_ETHTOOL_A_COALESCE_HEADER             1
#define WW_ETHTOOL_A_HEADER_DEV_NAME             2
#define WW_ETHTOOL_A_COALESCE_TX_AGGR_MAX_BYTES  26
#define WW_ETHTOOL_A_COALESCE_TX_AGGR_MAX_FRAMES 27
#define WW_ETHTOOL_A_COALESCE_TX_AGGR_TIME_USECS 28

/* resolve the "ethtool" genl family id on `fd`; 0 on failure */
static uint16_t
genl_resolve_family(int fd, const char *name)
{
	struct {
		struct nlmsghdr nlh;
		struct genlmsghdr genl;
		char buf[128];
	} req;
	struct sockaddr_nl sa = { .nl_family = AF_NETLINK };
	struct nlmsghdr *rh;
	struct rtattr *fa;
	/* the GETFAMILY reply carries the full ops/mcast-group lists and routinely
	 * exceeds 1 KB — a truncated reply must not be walked; union for alignment */
	union { char b[8192]; struct nlmsghdr h; } resp;
	ssize_t rlen;
	void *attrs;
	size_t alen;

	memset(&req, 0, sizeof(req));
	req.nlh.nlmsg_len = NLMSG_LENGTH(GENL_HDRLEN);
	req.nlh.nlmsg_type = GENL_ID_CTRL;
	req.nlh.nlmsg_flags = NLM_F_REQUEST;
	req.nlh.nlmsg_seq = 1;
	req.genl.cmd = CTRL_CMD_GETFAMILY;
	req.genl.version = 1;

	if (!nla_put(REQ_NLH(req), sizeof(req), CTRL_ATTR_FAMILY_NAME,
	             name, strlen(name) + 1))
		return 0;

	if (sendto(fd, &req, req.nlh.nlmsg_len, 0,
	           (struct sockaddr *)&sa, sizeof(sa)) < 0)
		return 0;

	rlen = nl_recv(fd, resp.b, sizeof(resp.b));

	if (rlen < (ssize_t)NLMSG_LENGTH(GENL_HDRLEN))
		return 0;

	rh = &resp.h;

	if (rh->nlmsg_len > (size_t)rlen)
		return 0;   /* truncated — never walk past the buffer */

	if (rh->nlmsg_type == NLMSG_ERROR || rh->nlmsg_type != GENL_ID_CTRL)
		return 0;

	attrs = (char *)NLMSG_DATA(rh) + GENL_HDRLEN;
	alen = rh->nlmsg_len - NLMSG_LENGTH(GENL_HDRLEN);
	fa = rta_find(attrs, alen, CTRL_ATTR_FAMILY_ID);

	if (!fa || RTA_PAYLOAD(fa) < sizeof(uint16_t))
		return 0;

	return *(uint16_t *)RTA_DATA(fa);
}

/*
 * rmnet_tx_aggr(name, max_bytes, max_frames, time_usecs): turn on mainline
 * rmnet uplink (egress) QMAP aggregation via the ethtool-netlink coalesce API
 * (ETHTOOL_A_COALESCE_TX_AGGR_*). The kernel default is max_frames=1 —
 * aggregation off — so the WDA-negotiated modem maxima only take effect once
 * the host side is switched on here. Best-effort: a false return simply leaves
 * the kernel default in place (no datapath impact).
 *   qmit.rmnet_tx_aggr("wwan0m1", 8192, 11, 800) -> true | false
 */
static uc_value_t *
qmit_rmnet_tx_aggr(uc_vm_t *vm, size_t nargs)
{
	uc_value_t *name = uc_fn_arg(0);
	uc_value_t *bytes = uc_fn_arg(1);
	uc_value_t *frames = uc_fn_arg(2);
	uc_value_t *usecs = uc_fn_arg(3);

	struct {
		struct nlmsghdr nlh;
		struct genlmsghdr genl;
		char buf[256];
	} req;
	struct sockaddr_nl sa = { .nl_family = AF_NETLINK };
	struct rtattr *hdr;
	uint32_t v_bytes, v_frames, v_usecs;
	uint16_t family;
	union { char b[1024]; struct nlmsghdr h; } resp;
	ssize_t rlen;
	int fd, err;

	last_errno = 0;

	if (ucv_type(name) != UC_STRING || ucv_type(bytes) != UC_INTEGER ||
	    ucv_type(frames) != UC_INTEGER || ucv_type(usecs) != UC_INTEGER) {
		last_errno = EINVAL;

		return ucv_boolean_new(false);
	}

	v_bytes = (uint32_t)ucv_int64_get(bytes);
	v_frames = (uint32_t)ucv_int64_get(frames);
	v_usecs = (uint32_t)ucv_int64_get(usecs);

	fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_GENERIC);

	if (fd < 0) {
		last_errno = errno;

		return ucv_boolean_new(false);
	}

	family = genl_resolve_family(fd, WW_ETHTOOL_GENL_NAME);

	if (!family) {
		last_errno = EPROTONOSUPPORT;
		close(fd);

		return ucv_boolean_new(false);
	}

	memset(&req, 0, sizeof(req));
	req.nlh.nlmsg_len = NLMSG_LENGTH(GENL_HDRLEN);
	req.nlh.nlmsg_type = family;
	req.nlh.nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK;
	req.nlh.nlmsg_seq = 2;
	req.genl.cmd = WW_ETHTOOL_MSG_COALESCE_SET;
	req.genl.version = WW_ETHTOOL_GENL_VERSION;

	hdr = nla_begin(REQ_NLH(req), sizeof(req),
	                WW_ETHTOOL_A_COALESCE_HEADER | NLA_F_NESTED);

	if (!hdr ||
	    !nla_put(REQ_NLH(req), sizeof(req), WW_ETHTOOL_A_HEADER_DEV_NAME,
	             ucv_string_get(name), ucv_string_length(name) + 1)) {
		last_errno = EMSGSIZE;
		close(fd);

		return ucv_boolean_new(false);
	}

	nla_end(REQ_NLH(req), hdr);

	if (!nla_put(REQ_NLH(req), sizeof(req), WW_ETHTOOL_A_COALESCE_TX_AGGR_MAX_BYTES,
	             &v_bytes, sizeof(v_bytes)) ||
	    !nla_put(REQ_NLH(req), sizeof(req), WW_ETHTOOL_A_COALESCE_TX_AGGR_MAX_FRAMES,
	             &v_frames, sizeof(v_frames)) ||
	    !nla_put(REQ_NLH(req), sizeof(req), WW_ETHTOOL_A_COALESCE_TX_AGGR_TIME_USECS,
	             &v_usecs, sizeof(v_usecs))) {
		last_errno = EMSGSIZE;
		close(fd);

		return ucv_boolean_new(false);
	}

	if (sendto(fd, &req, req.nlh.nlmsg_len, 0,
	           (struct sockaddr *)&sa, sizeof(sa)) < 0) {
		last_errno = errno;
		close(fd);

		return ucv_boolean_new(false);
	}

	rlen = nl_recv(fd, resp.b, sizeof(resp.b));
	close(fd);

	/* NLM_F_ACK: a missed/short ACK is a failure, not success (see rmnet_add) */
	if (rlen < (ssize_t)NLMSG_LENGTH(sizeof(struct nlmsgerr)) ||
	    resp.h.nlmsg_len > (size_t)rlen ||
	    resp.h.nlmsg_type != NLMSG_ERROR) {
		last_errno = EIO;

		return ucv_boolean_new(false);
	}

	err = ((struct nlmsgerr *)NLMSG_DATA(&resp.h))->error;

	if (err != 0) {
		last_errno = -err;

		return ucv_boolean_new(false);
	}

	return ucv_boolean_new(true);
}

/* --- syslog seam ----------------------------------------------------------
 * Log to /dev/log with real RFC3164 priorities so the daemon passes per-message
 * severity to the system logger, instead of everything arriving as daemon.err
 * through procd's stderr capture. connect()ing the datagram socket lets the
 * caller learn whether /dev/log is available and fall back to stderr when not.
 * Stock ucode has no AF_UNIX socket support, hence this small native seam. */
static int syslog_fd = -1;
static int syslog_facility = 3;            /* LOG_DAEMON */
static char syslog_ident[32] = "wwand";

static bool
syslog_connect(void)
{
	struct sockaddr_un sa = { .sun_family = AF_UNIX };
	int fd;

	fd = socket(AF_UNIX, SOCK_DGRAM | SOCK_CLOEXEC, 0);

	if (fd < 0)
		return false;

	strncpy(sa.sun_path, "/dev/log", sizeof(sa.sun_path) - 1);

	if (connect(fd, (struct sockaddr *)&sa, sizeof(sa)) < 0) {
		last_errno = errno;
		close(fd);

		return false;
	}

	syslog_fd = fd;

	return true;
}

/* syslog_open(ident?, facility?) -> bool available. Re-opens if already open. */
static uc_value_t *
qmit_syslog_open(uc_vm_t *vm, size_t nargs)
{
	uc_value_t *ident = uc_fn_arg(0);
	uc_value_t *facility = uc_fn_arg(1);

	last_errno = 0;

	if (ucv_type(ident) == UC_STRING) {
		strncpy(syslog_ident, ucv_string_get(ident), sizeof(syslog_ident) - 1);
		syslog_ident[sizeof(syslog_ident) - 1] = 0;
	}

	if (ucv_type(facility) == UC_INTEGER)
		syslog_facility = (int)ucv_int64_get(facility);

	if (syslog_fd >= 0) {
		close(syslog_fd);
		syslog_fd = -1;
	}

	return ucv_boolean_new(syslog_connect());
}

/* syslog_emit(severity, msg) -> bool sent. severity 0..7 (syslog numeric).
 * Reconnects once if logd was restarted; false lets the caller use stderr. */
static uc_value_t *
qmit_syslog_emit(uc_vm_t *vm, size_t nargs)
{
	uc_value_t *sev = uc_fn_arg(0);
	uc_value_t *msg = uc_fn_arg(1);
	char buf[2048];
	int pri, n;

	last_errno = 0;

	if (ucv_type(sev) != UC_INTEGER || ucv_type(msg) != UC_STRING) {
		last_errno = EINVAL;

		return ucv_boolean_new(false);
	}

	if (syslog_fd < 0 && !syslog_connect())
		return ucv_boolean_new(false);

	pri = (syslog_facility << 3) | ((int)ucv_int64_get(sev) & 7);
	n = snprintf(buf, sizeof(buf), "<%d>%s[%d]: %s",
	             pri, syslog_ident, (int)getpid(), ucv_string_get(msg));

	if (n < 0)
		return ucv_boolean_new(false);

	if (n >= (int)sizeof(buf))
		n = sizeof(buf) - 1;

	if (send(syslog_fd, buf, n, MSG_NOSIGNAL) < 0) {
		/* logd may have restarted — drop the stale socket, reconnect, retry */
		last_errno = errno;
		close(syslog_fd);
		syslog_fd = -1;

		if (!syslog_connect())
			return ucv_boolean_new(false);

		if (send(syslog_fd, buf, n, MSG_NOSIGNAL) < 0) {
			last_errno = errno;

			return ucv_boolean_new(false);
		}
	}

	return ucv_boolean_new(true);
}

static uc_value_t *
qmit_syslog_close(uc_vm_t *vm, size_t nargs)
{
	if (syslog_fd >= 0) {
		close(syslog_fd);
		syslog_fd = -1;
	}

	return ucv_boolean_new(true);
}

/*
 * pci_bar0_u32(bdf, offset[, value]): read one 32-bit register in the first
 * page of a PCI function's BAR0, or write `value` there and read it back (the
 * read flushes the posted write). Returns the value read, null on failure
 * (last_error says why).
 *
 * For the one register write a PCIe modem's recovery needs while NO driver is
 * bound: the MHI SoC reset request (MHI_SOC_RESET_REQ_OFFSET 0xb0, bit 0,
 * drivers/bus/mhi/host/internal.h:15-16, 6.18.55). The kernel offers it only
 * as /sys/bus/mhi/devices/mhiN/soc_reset, which exists only while
 * mhi-pci-generic holds the device — and the state it is needed in is the one
 * where the probe failed and the driver let go (hwops.uc). ucode cannot map
 * memory, hence this.
 *
 * Narrow on purpose: the path is built here from a strictly formed BDF (never
 * taken from the caller), only resource0, only the first 4 KiB, only aligned
 * 32-bit access. The function must have memory decoding on (it does after a
 * failed probe: pci_disable_device() clears only bus mastering, pci.c, 6.18.55);
 * without it every read is all ones, which the caller treats as "not MHI".
 */
static uc_value_t *
qmit_pci_bar0_u32(uc_vm_t *vm, size_t nargs)
{
	uc_value_t *bdf = uc_fn_arg(0);
	uc_value_t *off = uc_fn_arg(1);
	uc_value_t *val = uc_fn_arg(2);
	/* dddd:bb:dd.f, lower-case hex, the way sysfs names it */
	static const char shape[] = "xxxx:xx:xx.f";
	char path[96];
	const char *b;
	volatile uint32_t *regs;
	struct stat st = { 0 };
	int64_t o, v = 0;
	uint32_t rd;
	size_t i;
	int fd;

	last_errno = 0;

	if (ucv_type(bdf) != UC_STRING || ucv_type(off) != UC_INTEGER ||
	    (val && ucv_type(val) != UC_INTEGER)) {
		last_errno = EINVAL;

		return NULL;
	}

	b = ucv_string_get(bdf);

	if (strlen(b) != sizeof(shape) - 1) {
		last_errno = EINVAL;

		return NULL;
	}

	for (i = 0; i < sizeof(shape) - 1; i++) {
		bool ok = (shape[i] == 'x') ? ((b[i] >= '0' && b[i] <= '9') || (b[i] >= 'a' && b[i] <= 'f'))
		        : (shape[i] == 'f') ? (b[i] >= '0' && b[i] <= '7')
		        : (b[i] == shape[i]);

		if (!ok) {
			last_errno = EINVAL;

			return NULL;
		}
	}

	o = ucv_int64_get(off);

	if (val)
		v = ucv_int64_get(val);

	if (o < 0 || o > 4092 || (o & 3) || v < 0 || v > 0xffffffffLL) {
		last_errno = EINVAL;

		return NULL;
	}

	snprintf(path, sizeof(path), "/sys/bus/pci/devices/%s/resource0", b);

	fd = open(path, (val ? O_RDWR : O_RDONLY) | O_SYNC | O_CLOEXEC);

	if (fd < 0) {
		last_errno = errno;

		return NULL;
	}

	/* the file's size is the BAR's: never touch past it */
	if (fstat(fd, &st)) {
		last_errno = errno;
		close(fd);

		return NULL;
	}

	if (st.st_size < o + 4) {
		last_errno = ERANGE;
		close(fd);

		return NULL;
	}

	regs = mmap(NULL, 4096, val ? (PROT_READ | PROT_WRITE) : PROT_READ, MAP_SHARED, fd, 0);
	close(fd);

	if (regs == MAP_FAILED) {
		last_errno = errno;

		return NULL;
	}

	/* A device that is gone reads all ones here (a master abort), not a
	 * fault. What could fault is a removal of THIS function between the mmap
	 * and the access, which revokes the mapping; wwand's own removals run
	 * after these calls return, in the same thread. */
	if (val)
		regs[o / 4] = (uint32_t)v;

	rd = regs[o / 4];
	munmap((void *)regs, 4096);

	return ucv_int64_new(rd);
}

/*
 * set_iface_token(name, token): set (or clear) the IPv6 interface identifier
 * the kernel uses when it forms a SLAAC address from a received RA.
 *
 * `token` is an IPv6 literal; only its low 64 bits are used (the kernel copies
 * exactly those — inet6_set_iftoken(), addrconf.c:5941, 6.18.41). "::" clears it and
 * restores the default generation (stable-privacy, else EUI-64).
 *
 * Why this lives here and not in ucode: the attribute is IFLA_INET6_TOKEN,
 * nested two levels deep in IFLA_AF_SPEC -> AF_INET6, and ucode's rtnl module
 * does not expose it — its af_spec.inet6 table carries only `mode`, `flags` and
 * `conf` (lib/rtnl.c). Same reason IFLA_RMNET_FLAGS is encoded by hand above.
 * There is no procfs path either: /proc/sys/net/ipv6/conf/<if>/ has
 * addr_gen_mode and stable_secret but no token (checked on 6.18.41).
 *
 * The token wins over every other generation mode — addrconf_prefix_rcv()
 * checks it FIRST for a /64 PIO, before stable-privacy and EUI-64
 * (addrconf.c:2911-2924, 6.18.41) — and it only affects addresses formed from
 * RAs received AFTER it is set. A fresh inet6_dev starts with no token
 * (addrconf.c:452, 6.18.41), so a re-enumerated netdev needs it applied again.
 */
static uc_value_t *
qmit_set_iface_token(uc_vm_t *vm, size_t nargs)
{
	uc_value_t *name = uc_fn_arg(0);
	uc_value_t *token = uc_fn_arg(1);

	struct {
		struct nlmsghdr nlh;
		struct ifinfomsg ifi;
		char buf[256];
	} req;

	struct rtattr *afspec, *af6;
	struct sockaddr_nl sa = { .nl_family = AF_NETLINK };
	struct in6_addr tok;
	union { char b[1024]; struct nlmsghdr h; } resp;
	unsigned int idx;
	ssize_t rlen;
	int fd, err;

	last_errno = 0;

	if (ucv_type(name) != UC_STRING || ucv_type(token) != UC_STRING) {
		last_errno = EINVAL;

		return ucv_boolean_new(false);
	}

	if (inet_pton(AF_INET6, ucv_string_get(token), &tok) != 1) {
		last_errno = EINVAL;

		return ucv_boolean_new(false);
	}

	idx = if_nametoindex(ucv_string_get(name));

	if (!idx) {
		last_errno = ENODEV;

		return ucv_boolean_new(false);
	}

	memset(&req, 0, sizeof(req));
	req.nlh.nlmsg_len = NLMSG_LENGTH(sizeof(struct ifinfomsg));
	req.nlh.nlmsg_type = RTM_SETLINK;
	req.nlh.nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK;
	req.nlh.nlmsg_seq = 1;
	req.ifi.ifi_family = AF_UNSPEC;
	req.ifi.ifi_index = (int)idx;

	afspec = nla_begin(REQ_NLH(req), sizeof(req), IFLA_AF_SPEC);

	if (!afspec) {
		last_errno = EMSGSIZE;

		return ucv_boolean_new(false);
	}

	af6 = nla_begin(REQ_NLH(req), sizeof(req), AF_INET6);

	if (!af6 ||
	    !nla_put(REQ_NLH(req), sizeof(req), IFLA_INET6_TOKEN, &tok, sizeof(tok))) {
		last_errno = EMSGSIZE;

		return ucv_boolean_new(false);
	}

	nla_end(REQ_NLH(req), af6);
	nla_end(REQ_NLH(req), afspec);

	fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE);

	if (fd < 0) {
		last_errno = errno;

		return ucv_boolean_new(false);
	}

	if (sendto(fd, &req, req.nlh.nlmsg_len, 0,
	           (struct sockaddr *)&sa, sizeof(sa)) < 0) {
		last_errno = errno;
		close(fd);

		return ucv_boolean_new(false);
	}

	rlen = nl_recv(fd, resp.b, sizeof(resp.b));
	close(fd);

	/* NLM_F_ACK guarantees an nlmsgerr reply; a short read is a failure, not
	 * a silent success (the caller would believe the token is in place) */
	if (rlen < (ssize_t)NLMSG_LENGTH(sizeof(struct nlmsgerr)) ||
	    resp.h.nlmsg_len > (size_t)rlen ||
	    resp.h.nlmsg_type != NLMSG_ERROR) {
		last_errno = EIO;

		return ucv_boolean_new(false);
	}

	err = ((struct nlmsgerr *)NLMSG_DATA(&resp.h))->error;

	if (err != 0) {
		last_errno = -err;

		return ucv_boolean_new(false);
	}

	return ucv_boolean_new(true);
}

/*
 * rmnet_info(netdev): what the VENDOR QMAP driver knows about its own setup,
 * asked instead of derived.
 *
 * Quectel's out-of-tree drivers (pcie_mhi's mhi_netdev_quectel, and qmi_wwan_q
 * on USB) answer SIOCDEVPRIVATE+3 — 0x89F3 — by copying an RMNET_INFO out to
 * the caller. quectel-cm uses exactly this. The struct, verbatim from
 * mhi_netdev_quectel.c:283-293 (the copy in package/feeds/wwand/pcie_mhi):
 *
 *     typedef struct {
 *         unsigned int size;                // = sizeof(RMNET_INFO)
 *         unsigned int rx_urb_size;
 *         unsigned int ep_type;             // 3 = DATA_EP_TYPE_PCIE
 *         unsigned int iface_id;
 *         unsigned int qmap_mode;
 *         unsigned int qmap_version;        // 5 = QMAP v1, 9 = QMAP v5
 *         unsigned int dl_minimum_padding;
 *         char ifname[8][16];
 *         unsigned char mux_id[8];
 *     } RMNET_INFO;
 *
 * Why it is worth a C helper at all: the datapath currently DERIVES the QMAP
 * version from the `qmap_size` sysfs attribute and computes the mux ids as
 * `0x80 + channel` from a constant read out of the driver source. Both are
 * right today and both are side-channel reads of a compile-time table. This
 * asks the table directly, and brings dl_minimum_padding with it — a value
 * nothing else exposes.
 *
 * The driver answers only when it is actually in rmnet mode
 * (`if (mhi_netdev->use_rmnet_usb)`, :2556-2559); otherwise the ioctl returns
 * -EOPNOTSUPP. A failure is therefore ORDINARY — every mainline driver, and a
 * vendor driver not in QMAP mode, will refuse it — so this returns null rather
 * than raising, and the caller keeps its derivation.
 *
 * TWO THINGS THE PROTOCOL DOES NOT DO, and both decide the code below.
 *
 * It carries no userspace buffer length: the driver copies ITS OWN
 * `sizeof(RMNET_INFO)` (:2558) and cannot be told how much room there is. A
 * driver whose struct is larger than ours would therefore write past the object
 * we hand it — before any check of ours could run. So the buffer is
 * deliberately over-sized and the struct is read out of its head; the ioctl can
 * then only overrun something that is already slack.
 *
 * And `size` is the only version marker there is. A driver reporting a
 * different one has a layout we cannot interpret — a longer struct is not
 * "ours plus extra", the prefix is only conventionally stable — so the match is
 * EXACT. Accepting `>=` would read whatever that driver happened to put at our
 * offsets and call it a mux id.
 */

#define WWAND_RMNET_INFO_IOCTL   0x89F3
#define WWAND_RMNET_MAX_LINKS    8

typedef struct {
	unsigned int size;
	unsigned int rx_urb_size;
	unsigned int ep_type;
	unsigned int iface_id;
	unsigned int qmap_mode;
	unsigned int qmap_version;
	unsigned int dl_minimum_padding;
	char ifname[WWAND_RMNET_MAX_LINKS][16];
	unsigned char mux_id[WWAND_RMNET_MAX_LINKS];
} wwand_rmnet_info_t;

static uc_value_t *
qmit_rmnet_info(uc_vm_t *vm, size_t nargs)
{
	uc_value_t *name = uc_fn_arg(0);
	/* Room for a driver whose struct grew: the ioctl writes sizeof(ITS struct)
	   with no regard for ours. 1 KB is ~6x the 164 bytes in the vendor source
	   and costs nothing on the stack. */
	union {
		wwand_rmnet_info_t info;
		unsigned char slack[1024];
	} buf;
	wwand_rmnet_info_t *info = &buf.info;
	struct ifreq ifr;
	uc_value_t *obj, *names, *ids;
	int fd, rc, i;

	last_errno = 0;

	if (ucv_type(name) != UC_STRING) {
		last_errno = EINVAL;
		return NULL;
	}

	fd = socket(AF_INET, SOCK_DGRAM, 0);

	if (fd < 0) {
		last_errno = errno;
		return NULL;
	}

	memset(&buf, 0, sizeof(buf));
	memset(&ifr, 0, sizeof(ifr));
	strncpy(ifr.ifr_name, ucv_string_get(name), IFNAMSIZ - 1);
	ifr.ifr_data = (void *)&buf;

	rc = ioctl(fd, WWAND_RMNET_INFO_IOCTL, &ifr);
	last_errno = (rc < 0) ? errno : 0;
	close(fd);

	/* Not a vendor QMAP driver, or not in QMAP mode. The expected answer on
	   every mainline driver — the caller falls back to its derivation. */
	if (rc < 0)
		return NULL;

	/* A struct that is not exactly ours is one we cannot read: `size` is the
	   only version marker, and at a different one the offsets below mean
	   whatever that driver put there. EPROTO so the caller can tell this apart
	   from "the ioctl refused", which is the ordinary case. */
	if (info->size != sizeof(wwand_rmnet_info_t)) {
		last_errno = EPROTO;
		return NULL;
	}

	obj = ucv_object_new(vm);

	ucv_object_add(obj, "rx_urb_size", ucv_uint64_new(info->rx_urb_size));
	ucv_object_add(obj, "ep_type", ucv_uint64_new(info->ep_type));
	ucv_object_add(obj, "iface_id", ucv_uint64_new(info->iface_id));
	ucv_object_add(obj, "qmap_mode", ucv_uint64_new(info->qmap_mode));
	ucv_object_add(obj, "qmap_version", ucv_uint64_new(info->qmap_version));
	ucv_object_add(obj, "dl_minimum_padding", ucv_uint64_new(info->dl_minimum_padding));

	/* Only the first `qmap_mode` entries are meaningful — the arrays are fixed
	   at 8 and the rest is zero padding, not channels. */
	names = ucv_array_new(vm);
	ids = ucv_array_new(vm);

	for (i = 0; i < WWAND_RMNET_MAX_LINKS && (unsigned int)i < info->qmap_mode; i++) {
		char nm[17];

		memcpy(nm, info->ifname[i], 16);
		nm[16] = 0;

		ucv_array_push(names, ucv_string_new(nm));
		ucv_array_push(ids, ucv_uint64_new(info->mux_id[i]));
	}

	ucv_object_add(obj, "ifname", names);
	ucv_object_add(obj, "mux_id", ids);

	return obj;
}

/*
 * wwan_add(name, parentdev, link_id): one more session netdev on a modem
 * of the kernel's wwan framework (mtk_t7xx, mhi_wwan_mbim) — what
 * `ip link add NAME parentdev wwan0 type wwan linkid N` sends. The generic
 * ucode rtnl module knows neither the `wwan` kind nor IFLA_PARENT_DEV_NAME.
 *
 * The framework refuses VLANs on these netdevs (NETIF_F_VLAN_CHALLENGED and
 * ARPHRD_NONE, net/8021q/vlan.c:133-136 against t7xx_netdev.c:235,251, linux
 * 6.18.55), so this is how a second MBIM session gets a netdev there at all.
 * The kernel needs both IFLA_PARENT_DEV_NAME (the wwan DEVICE, /sys/class/wwan,
 * not a netdev) and IFLA_WWAN_LINK_ID, or answers EINVAL
 * (wwan_rtnl_validate, wwan_core.c:919-931).
 *
 * link_id is limited to the MBIM session range 0..255 here; the driver
 * enforces its own lower bound (t7xx: below NIC_DEV_MAX 21,
 * t7xx_netdev.c:297) and its refusal comes back as last_error().
 */
static uc_value_t *
qmit_wwan_add(uc_vm_t *vm, size_t nargs)
{
	uc_value_t *name = uc_fn_arg(0);
	uc_value_t *parent = uc_fn_arg(1);
	uc_value_t *link_id = uc_fn_arg(2);

	struct {
		struct nlmsghdr nlh;
		struct ifinfomsg ifi;
		char buf[512];
	} req;

	struct rtattr *linkinfo, *infodata;
	struct sockaddr_nl sa = { .nl_family = AF_NETLINK };
	uint32_t id;
	/* union: nlmsghdr alignment for the recv buffer (see rmnet_add) */
	union { char b[1024]; struct nlmsghdr h; } resp;
	ssize_t rlen;
	int fd, err;

	last_errno = 0;

	if (ucv_type(name) != UC_STRING || ucv_type(parent) != UC_STRING ||
	    ucv_type(link_id) != UC_INTEGER ||
	    ucv_int64_get(link_id) < 0 || ucv_int64_get(link_id) > 255) {
		last_errno = EINVAL;

		return ucv_boolean_new(false);
	}

	id = (uint32_t)ucv_int64_get(link_id);

	memset(&req, 0, sizeof(req));
	req.nlh.nlmsg_len = NLMSG_LENGTH(sizeof(struct ifinfomsg));
	req.nlh.nlmsg_type = RTM_NEWLINK;
	req.nlh.nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK | NLM_F_CREATE | NLM_F_EXCL;
	req.nlh.nlmsg_seq = 1;
	req.ifi.ifi_family = AF_UNSPEC;

	if (!nla_put(REQ_NLH(req), sizeof(req), IFLA_IFNAME,
	             ucv_string_get(name), ucv_string_length(name) + 1) ||
	    !nla_put(REQ_NLH(req), sizeof(req), IFLA_PARENT_DEV_NAME,
	             ucv_string_get(parent), ucv_string_length(parent) + 1)) {
		last_errno = EMSGSIZE;

		return ucv_boolean_new(false);
	}

	linkinfo = nla_begin(REQ_NLH(req), sizeof(req), IFLA_LINKINFO);

	if (!linkinfo ||
	    !nla_put(REQ_NLH(req), sizeof(req), IFLA_INFO_KIND, "wwan", 5)) {
		last_errno = EMSGSIZE;

		return ucv_boolean_new(false);
	}

	infodata = nla_begin(REQ_NLH(req), sizeof(req), IFLA_INFO_DATA);

	if (!infodata ||
	    !nla_put(REQ_NLH(req), sizeof(req), IFLA_WWAN_LINK_ID, &id, sizeof(id))) {
		last_errno = EMSGSIZE;

		return ucv_boolean_new(false);
	}

	nla_end(REQ_NLH(req), infodata);
	nla_end(REQ_NLH(req), linkinfo);

	fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE);

	if (fd < 0) {
		last_errno = errno;

		return ucv_boolean_new(false);
	}

	if (sendto(fd, &req, req.nlh.nlmsg_len, 0,
	           (struct sockaddr *)&sa, sizeof(sa)) < 0) {
		last_errno = errno;
		close(fd);

		return ucv_boolean_new(false);
	}

	rlen = nl_recv(fd, resp.b, sizeof(resp.b));
	close(fd);

	/* NLM_F_ACK: a missed/short ACK is a failure, not success (see rmnet_add) */
	if (rlen < (ssize_t)NLMSG_LENGTH(sizeof(struct nlmsgerr)) ||
	    resp.h.nlmsg_len > (size_t)rlen ||
	    resp.h.nlmsg_type != NLMSG_ERROR) {
		last_errno = EIO;

		return ucv_boolean_new(false);
	}

	err = ((struct nlmsgerr *)NLMSG_DATA(&resp.h))->error;

	if (err != 0) {
		last_errno = -err;

		return ucv_boolean_new(false);
	}

	return ucv_boolean_new(true);
}

static const uc_function_list_t global_fns[] = {
	{ "open",          qmit_open },
	{ "open_tty",      qmit_open_tty },
	{ "qrtr_open",     qmit_qrtr_open },
	{ "spawn",         qmit_spawn },
	{ "rmnet_add",     qmit_rmnet_add },
	{ "wwan_add",      qmit_wwan_add },
	{ "wwan_info",     qmit_wwan_info },
	{ "rmnet_mux_id",  qmit_rmnet_mux_id },
	{ "rmnet_flags_set", qmit_rmnet_flags_set },
	{ "rmnet_tx_aggr", qmit_rmnet_tx_aggr },
	{ "rmnet_info",    qmit_rmnet_info },
	{ "set_iface_token", qmit_set_iface_token },
	{ "pci_bar0_u32",  qmit_pci_bar0_u32 },
	{ "last_error",    qmit_last_error },
	{ "syslog_open",   qmit_syslog_open },
	{ "syslog_emit",   qmit_syslog_emit },
	{ "syslog_close",  qmit_syslog_close },
};

/* wwand-xfrm.c: the generic NETLINK_XFRM binding, registered as scope.xfrm */
void wwand_xfrm_register(uc_vm_t *vm, uc_value_t *scope);

void
uc_module_init(uc_vm_t *vm, uc_value_t *scope)
{
	uc_function_list_register(scope, global_fns);

	transport_type = uc_type_declare(vm, "wwand.io", transport_fns, qmit_free);

	wwand_xfrm_register(vm, scope);
}
