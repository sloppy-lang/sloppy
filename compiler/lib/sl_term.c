/* The C half of `import std/term`: the terminal's settings, put back however the program ends or is stopped, and keys read from what stdin sends. */
#include "sl_term.h"

#include <errno.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <unistd.h>

bool sl_term_is_terminal(int64_t fd) { return fd >= 0 && fd <= 2 && isatty((int)fd); }

bool sl_term_colors(int64_t fd) {
    static _Atomic int8_t known[3]; /* 0 until it's asked, then 1 for off and 2 for on */
    if (fd < 0 || fd > 2) return false;
    if (!known[fd]) known[fd] = sl_colors_for((int)fd) ? 2 : 1;
    return known[fd] == 2;
}

int64_t sl_term_size(void) {
    static const int fds[] = {STDOUT_FILENO, STDERR_FILENO, STDIN_FILENO};
    for (int i = 0; i < 3; i++) {
        struct winsize size;
        if (ioctl(fds[i], TIOCGWINSZ, &size) == 0 && size.ws_col > 0 && size.ws_row > 0) return (int64_t)size.ws_col << 32 | size.ws_row;
    }
    return -1;
}

/* The settings. */

static struct termios before; /* as the terminal was before it was last changed from mode 0 */
static volatile sig_atomic_t mode;
static bool hooked;
static void (*quick_exit_before)(void);

static void apply(int to) {
    struct termios t = before;
    if (to == 1) {
        /* Input comes a byte at a time, with nothing done to it, and Ctrl+C is a key. Output is left alone, so a line break still starts a new line. */
        t.c_iflag &= ~(tcflag_t)(BRKINT | ICRNL | INPCK | ISTRIP | IXON);
        t.c_cflag |= CS8;
        t.c_lflag &= ~(tcflag_t)(ECHO | ICANON | IEXTEN | ISIG);
        t.c_cc[VMIN] = 1;
        t.c_cc[VTIME] = 0;
    } else if (to == 2) {
        t.c_lflag &= ~(tcflag_t)ECHO;
        t.c_lflag |= ECHONL;
    }
    tcsetattr(STDIN_FILENO, TCSANOW, &t);
}

/* Signals that end or stop the program while the terminal's changed: it's put back, the signal goes where it would have, and if the program goes on, the terminal is
 * changed again. SIGCONT changes it again after a stop. */
static const int SIGNALS[] = {SIGHUP, SIGINT, SIGQUIT, SIGTERM, SIGTSTP, SIGCONT};
#define SIGNAL_COUNT (int)(sizeof SIGNALS / sizeof SIGNALS[0])
static struct sigaction passed[SIGNAL_COUNT]; /* where each goes on to */

static int slot(int sig) {
    for (int i = 0; i < SIGNAL_COUNT; i++)
        if (SIGNALS[i] == sig) return i;
    return -1;
}

static void on_signal(int sig, siginfo_t *info, void *context);

static bool ours(int sig) {
    struct sigaction current;
    return sigaction(sig, NULL, &current) == 0 && (current.sa_flags & SA_SIGINFO) && current.sa_sigaction == on_signal;
}

/* Whatever has a signal now is where it's passed on to. One that's ignored is left so, as a program it starts would inherit that. */
static void take_signals(void) {
    struct sigaction mine = {.sa_sigaction = on_signal, .sa_flags = SA_SIGINFO | SA_RESTART}, current;
    sigemptyset(&mine.sa_mask);
    for (int i = 0; i < SIGNAL_COUNT; i++) {
        if (sigaction(SIGNALS[i], NULL, &current) != 0 || current.sa_handler == SIG_IGN || ((current.sa_flags & SA_SIGINFO) && current.sa_sigaction == on_signal)) continue;
        passed[i] = current;
        sigaction(SIGNALS[i], &mine, NULL);
    }
}

static void give_back_signals(void) {
    for (int i = 0; i < SIGNAL_COUNT; i++)
        if (ours(SIGNALS[i])) sigaction(SIGNALS[i], &passed[i], NULL);
}

static void on_signal(int sig, siginfo_t *info, void *context) {
    const int saved = errno;
    const struct sigaction next = passed[slot(sig)];
    if (sig != SIGCONT) apply(0);
    if (next.sa_flags & SA_SIGINFO) {
        next.sa_sigaction(sig, info, context);
    } else if (next.sa_handler != SIG_DFL && next.sa_handler != SIG_IGN) {
        next.sa_handler(sig);
    } else if (next.sa_handler == SIG_DFL && sig != SIGCONT) {
        /* What it does by itself: ends the program, or stops it until it's continued. */
        struct sigaction plain = {.sa_handler = SIG_DFL};
        sigemptyset(&plain.sa_mask);
        sigaction(sig, &plain, NULL);
        sigset_t just;
        sigemptyset(&just);
        sigaddset(&just, sig);
        sigprocmask(SIG_UNBLOCK, &just, NULL);
        raise(sig);
    }
    /* Still going: what the signal goes to now, as a handler can change that, as `program`'s does, is where it's passed on to next. */
    if (mode) {
        take_signals();
        apply(mode);
    }
    errno = saved;
}

/* `sl_signal_passer`. */
static bool pass(int sig, void (*next)(int), bool always) {
    const int i = slot(sig);
    if (i < 0 || !ours(sig)) return false;
    if (!always && (passed[i].sa_flags & SA_SIGINFO || (passed[i].sa_handler != SIG_DFL && passed[i].sa_handler != sl_flushing_signal_handler))) return false;
    struct sigaction to = {.sa_handler = next, .sa_flags = SA_RESTART};
    sigemptyset(&to.sa_mask);
    passed[i] = to;
    return true;
}

/* While the terminal's changed, the signal comes to `on_signal` first, which puts it back. */
void sl_term_interrupt(void) { raise(SIGINT); }

static void put_back(void) {
    if (mode) apply(0);
}

static void put_back_quickly(void) {
    put_back();
    if (quick_exit_before) quick_exit_before();
}

/* `sl_terminal_lend`: what the terminal was set to is put back after, read again from the terminal as the other program left it. */
static void lend(bool lend) {
    static int64_t lent;
    if (lend) lent = sl_term_mode(0);
    else sl_term_mode(lent);
}

int64_t sl_term_mode(int64_t to) {
    const int64_t was = mode;
    if (to == was || to < 0 || to > 2) return was;
    if (!was) {
        if (tcgetattr(STDIN_FILENO, &before) != 0) return was; /* stdin isn't a terminal */
        if (!hooked) {
            hooked = true;
            atexit(put_back);
            quick_exit_before = __atomic_exchange_n(&sl_before_quick_exit, put_back_quickly, __ATOMIC_ACQ_REL); /* in one step: see sl_log.c */
            sl_signal_passer = pass;
            sl_terminal_lend = lend;
        }
        take_signals();
    }
    mode = (sig_atomic_t)to;
    apply((int)to);
    if (!to) give_back_signals();
    return was;
}

/* Keys. */

enum { KEY_CHAR, KEY_CTRL, KEY_ALT, KEY_NAMED, KEY_F };
enum { ENTER, TAB, BACK_TAB, BACKSPACE, ESCAPE, UP, DOWN, LEFT, RIGHT, HOME, END, PAGE_UP, PAGE_DOWN, INSERT, DELETE };
#define KEY(kind, n) ((int64_t)(kind) << 24 | (int64_t)(n))
#define NONE (-2) /* a sequence this doesn't know, or one cut short, which is dropped */
#define WAIT_NS 50000000 /* how long the rest of a sequence may take to come, after which an Escape is only that */

static int64_t held = -1; /* a byte read too far, which comes next */

static int64_t next_byte(int64_t wait_ns) {
    const int64_t b = held;
    if (b >= 0) {
        held = -1;
        return b;
    }
    return sl_stdin_byte(wait_ns);
}

/* The rest of a character that starts with `first`, or U+FFFD where it isn't one. */
static int64_t utf8_rest(int64_t first) {
    static const int64_t least[] = {0, 0x80, 0x800, 0x10000};
    const int more = first >= 0xF5 ? -1 : first >= 0xF0 ? 3 : first >= 0xE0 ? 2 : first >= 0xC2 ? 1 : -1;
    if (more < 0) return 0xFFFD;
    int64_t code = first & (0x3F >> more);
    for (int i = 0; i < more; i++) {
        const int64_t b = next_byte(WAIT_NS);
        if (b < 0) return 0xFFFD;
        if ((b & 0xC0) != 0x80) {
            held = b;
            return 0xFFFD;
        }
        code = code << 6 | (b & 0x3F);
    }
    return code < least[more] || (code >= 0xD800 && code <= 0xDFFF) || code > 0x10FFFF ? 0xFFFD : code;
}

/* After `ESC O` or a CSI with no number before its last byte. */
static int64_t lettered(int64_t b) {
    switch (b) {
    case 'A': return KEY(KEY_NAMED, UP);
    case 'B': return KEY(KEY_NAMED, DOWN);
    case 'C': return KEY(KEY_NAMED, RIGHT);
    case 'D': return KEY(KEY_NAMED, LEFT);
    case 'H': return KEY(KEY_NAMED, HOME);
    case 'F': return KEY(KEY_NAMED, END);
    case 'Z': return KEY(KEY_NAMED, BACK_TAB);
    case 'P': case 'Q': case 'R': case 'S': return KEY(KEY_F, b - 'P' + 1);
    default: return NONE;
    }
}

/* `ESC [`, then numbers split by `;` and a last byte. Only the first number matters here: the others say which of Shift, Alt and Ctrl were held. */
static int64_t csi(void) {
    int64_t first = -1, n = 0;
    for (int i = 0; i < 32; i++) {
        const int64_t b = next_byte(WAIT_NS);
        if (b < 0) return NONE;
        if (b >= '0' && b <= '9') {
            if (n < 1000) n = n * 10 + (b - '0');
        } else if (b == ';') {
            if (first < 0) first = n;
            n = 0;
        } else if (b >= 0x40 && b <= 0x7E) {
            if (first < 0) first = n;
            if (b != '~') return lettered(b);
            switch (first) {
            case 1: case 7: return KEY(KEY_NAMED, HOME);
            case 2: return KEY(KEY_NAMED, INSERT);
            case 3: return KEY(KEY_NAMED, DELETE);
            case 4: case 8: return KEY(KEY_NAMED, END);
            case 5: return KEY(KEY_NAMED, PAGE_UP);
            case 6: return KEY(KEY_NAMED, PAGE_DOWN);
            case 11: case 12: case 13: case 14: case 15: return KEY(KEY_F, first - 10);
            case 17: case 18: case 19: case 20: case 21: return KEY(KEY_F, first - 11);
            case 23: case 24: return KEY(KEY_F, first - 12);
            default: return NONE;
            }
        }
    }
    return NONE;
}

static int64_t escape(void) {
    const int64_t b = next_byte(WAIT_NS);
    if (b < 0) return KEY(KEY_NAMED, ESCAPE);
    if (b == '[') return csi();
    if (b == 'O') {
        const int64_t c = next_byte(WAIT_NS);
        return c < 0 ? KEY(KEY_ALT, 'O') : lettered(c);
    }
    if (b < 32 || b == 127) {
        held = b;
        return KEY(KEY_NAMED, ESCAPE);
    }
    return KEY(KEY_ALT, b < 0x80 ? b : utf8_rest(b));
}

int64_t sl_term_read_key(void) {
    for (;;) {
        const int64_t b = next_byte(-1);
        if (b < 0) return -1;
        int64_t key;
        switch (b) {
        case 27: key = escape(); break;
        case '\r': case '\n': key = KEY(KEY_NAMED, ENTER); break;
        case '\t': key = KEY(KEY_NAMED, TAB); break;
        case 8: case 127: key = KEY(KEY_NAMED, BACKSPACE); break;
        case 0: key = KEY(KEY_CTRL, ' '); break;
        default:
            key = b < 27 ? KEY(KEY_CTRL, 'a' + b - 1) : b < 32 ? KEY(KEY_CTRL, b + 64) : b < 0x80 ? KEY(KEY_CHAR, b) : KEY(KEY_CHAR, utf8_rest(b));
        }
        if (key >= 0) return key;
    }
}
