#include "shim.h"
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
/* A pretend macOS: windows with frames, one focus, and a script of what the user does. */
typedef struct {
    uint32_t id, app, flags;
    double x, y, w, h;
    bool live, parked;
    double minw; /* it refuses to be narrower */
} W;
static W ws[16];
static int nw;
static uint32_t focus;
static uint64_t now = 10000;
static HcEvent q[64];
static int ql;
static uint32_t ks[512];
static size_t kn;
static int step, fails;
static bool caps;
static double bw;
static char status[128];
static int places;
static char cmd[128];
static W *f(uint32_t id) {
    for (int i = 0; i < nw; i++)
        if (ws[i].live && ws[i].id == id)
            return &ws[i];
    return NULL;
}
static void ev(uint32_t k, uint32_t id, double x, double y) { q[ql++] = (HcEvent){k, id, x, y}; }
static void neww(uint32_t id, uint32_t app, uint32_t flags) { ws[nw++] = (W){id, app, flags, 200, 200, 500, 400, true, false, 0}; }
static void press(uint32_t code, uint32_t mods) {
    for (size_t i = 0; i < kn; i++)
        if ((ks[i] & 0xffff) == code && (ks[i] >> 16 & 255) == mods) {
            ev(HC_KEY, (uint32_t)i, 0, 0);
            return;
        }
    printf("NO BIND %u %u\n", code, mods);
    fails++;
}
#define T(c)                                                                                                                     \
    do {                                                                                                                         \
        if (!(c)) {                                                                                                              \
            printf("FAIL step %d: %s\n", step, #c);                                                                              \
            fails++;                                                                                                             \
        }                                                                                                                        \
    } while (0)
/* The second run plays a restart of the Mac: the same windows with other numbers, one of them late. */
static uint32_t shift;
void hc_app(void) {
    if (getenv("SIM_AGAIN")) {
        shift = 100;
        for (uint32_t i = 3; i; i--) neww(i + shift, i == 1 ? 1 : 2, 0);
        ws[1].minw = 2000;
        focus = 3 + shift;
        return;
    }
    neww(1, 1, 0);
    neww(2, 2, 0);
    neww(3, 2, 0);
    ws[2].x = 3200;
    ws[2].y = 300;
    neww(4, 3, HC_FLOAT);
    focus = 1;
}
bool hc_alone(void) { return true; }
static bool asked, allowed;
bool hc_trusted(bool a) { return allowed; }
void hc_wait(uint32_t m) { allowed = asked; } /* granted while the window shows */
void hc_watch(bool g) {}
void hc_wait_exit(uint32_t p) {}
void hc_watch_mouse(bool b) {}
void hc_restore(void) { printf("restore called\n"); }
uint64_t hc_now_ms(void) { return now += 5; }
/* A short wait passes when nothing else happens; a long one only when the script moves the clock. */
static uint64_t due;
static bool rushed; /* the next thing happens before any wait ends */
void hc_settle_after(uint32_t m) { due = now + m; }
static bool settles(void) {
    if (rushed || !due || due > now + 1000) return false;
    if (now < due) now = due;
    due = 0;
    ev(HC_SETTLE, 0, 0, 0);
    return true;
}
static W *list[16];
uint64_t hc_sync(bool front_first) {
    int n = 0;
    for (int i = 0; i < nw; i++)
        if (ws[i].live)
            list[n++] = &ws[i];
    return n;
}
static void out(W *w, HcWindow *o) { *o = (HcWindow){w->id, w->flags, 0, 0, w->x, w->y, w->w, w->h}; }
void hc_window(uint64_t i, HcWindow *o) { out(list[i], o); }
uint64_t hc_window_text(uint32_t id, uint32_t what, uint8_t *o, size_t cap) {
    W *w = f(id);
    char b[32];
    snprintf(b, 32, "%s%u", what == 2 ? "title" : "app", what == 2 ? w->id - shift : w->app);
    memcpy(o, b, strlen(b));
    return strlen(b);
}
bool hc_frame(uint32_t id, HcWindow *o) {
    W *w = f(id);
    if (!w)
        return false;
    out(w, o);
    return true;
}
void hc_place(uint32_t id, double x, double y, double w, double h, bool p) {
    W *a = f(id);
    places++;
    if (!a) {
        printf("FAIL place of dead %u\n", id);
        fails++;
        return;
    }
    a->x = x;
    a->y = y;
    if (!p) {
        a->w = w > a->minw ? w : a->minw;
        a->h = h;
    }
    a->parked = p;
}
void hc_focus(uint32_t id) {
    if (!f(id)) {
        printf("FAIL focus dead\n");
        fails++;
    }
    focus = id;
    ev(HC_FOCUS, 1, 0, 0);
}
void hc_focus_none(void) { focus = 0; }
void hc_raise(uint32_t id) {}
uint32_t hc_focused(void) { return focus; }
void hc_close(uint32_t id) {
    W *w = f(id);
    if (!w)
        return;
    w->live = false;
    /* macOS hands the focus to another window of the app, even a parked one, before we hear of it */
    focus = 0;
    for (int i = 0; i < nw; i++)
        if (ws[i].live && ws[i].app == w->app)
            focus = ws[i].id;
    ev(HC_SYNC, 0, 0, 0);
    ev(HC_FOCUS, 1, 0, 0);
}
uint64_t hc_displays(void) { return 2; }
void hc_display(uint64_t i, HcDisplay *o) {
    *o = i ? (HcDisplay){22, 0, 3008, 98, 1512, 982, 3008, 130, 1512, 950}
           : (HcDisplay){11, 0, 0, 0, 3008, 1692, 0, 30, 3008, 1662};
}
bool hc_keys_start(void) { return true; }
void hc_keys_set(const uint32_t *p, size_t n, bool d) {
    memcpy(ks, p, n * 4);
    kn = n;
}
uint32_t hc_key_code(const uint8_t *s, size_t n) {
    static const char *k[] = {"return", "e", "q", "t", "f", "m", "j", "tab", "left", "right", "up", "down", "1",
                              "2",      "3", "4", "5", "6", "7", "8", "9",   "0",    "p",     "s",  "k",    "r", "z"};
    for (int i = 0; i < 27; i++)
        if (strlen(k[i]) == n && !memcmp(k[i], s, n))
            return i;
    return 0xffff;
}
enum { K_q = 2, K_t = 3, K_f = 4, K_left = 8, K_right = 9, K_1 = 12, K_2 = 13, K_3 = 14, K_s = 23, K_z = 26, HY = 16, SH = 1, CT = 2 };
bool hc_caps(bool on) {
    caps = on;
    return true;
}
void hc_border(double x, double y, double w, double h, double t, double r, uint32_t a, uint32_t b) { bw = w; }
void hc_help(const uint8_t *s, size_t n, double x, double y) { printf("help: %.*s\n", (int)(n < 60 ? n : 60), s); }
void hc_status(const uint8_t *s, size_t n) { snprintf(status, 128, "%.*s", (int)n, s); }
static char card[600];
void hc_card(const uint8_t *s, size_t n, double x, double y) { snprintf(card, 600, "%.*s", (int)n, s); }
void hc_welcome(bool on) { asked = on; }
uint64_t hc_command(uint8_t *o, size_t c) {
    memcpy(o, cmd, strlen(cmd));
    return strlen(cmd);
}
void hc_post_command(const uint8_t *s, size_t n) {}
void hc_exec(const uint8_t *s, size_t n) { printf("exec: %.*s\n", (int)n, s); }
uint64_t hc_resource(const uint8_t *s, size_t n, uint8_t *o, size_t c) { return 0; }
static bool vis(uint32_t id) {
    W *w = f(id);
    return w && !w->parked;
}
static void again(void) {
    switch (step) {
    case 0:
        T(places == 0 || f(102)->w == 2000);
        T(!*card); /* seen once, it stays away */
        T(!f(104));
        neww(104, 3, HC_FLOAT);
        focus = 104;
        ev(HC_SYNC, 0, 0, 0);
        ev(HC_FOCUS, 1, 0, 0);
        break;
    case 1:
        T(f(104)->x == 777 && f(104)->w == 640);
        T(!vis(101));
        ev(HC_QUIT, 0, 0, 0);
        break;
    default:
        printf("did not quit\n");
        exit(3);
    }
    step++;
}
void hc_next(HcEvent *o) {
    static double x2, x3;
    while (!ql) {
        static int idle;
        if (settles()) continue;
        if (shift) {
            again();
            continue;
        }
        switch (step) {
        case 0:
            T(caps);
            T(allowed && !asked);
            T(!strncmp(card, "Change de fen", 13)); /* the tutorial opens by itself */
            T(f(1)->x == 10 && f(1)->w == 1489);
            T(f(2)->x == 1509 && f(2)->y == 40 && f(2)->h == 1642);
            T(f(3)->x == 3018 && f(3)->w == 1492);
            T(f(4)->x == 200 && f(4)->w == 500);
            T(bw > 0);
            T(!strcmp(status, "[1] 2"));
            press(K_right, HY);
            break;
        case 1:
            T(!strncmp(card, "Déplace", 7));
            T(focus == 2);
            press(K_right, HY);
            break;
        case 2:
            T(focus == 3);
            T(!strcmp(status, "1 [2]"));
            press(K_1, HY);
            break;
        case 3:
            T(focus == 2);
            press(K_3, HY);
            break; /* empty workspace */
        case 4:
            T(focus == 0);
            T(!vis(1) && !vis(2) && !vis(4) && vis(3));
            T(bw == 0);
            T(f(1)->x == 3007);
            neww(5, 1, 0);
            focus = 5;
            ev(HC_SYNC, 0, 0, 0);
            ev(HC_FOCUS, 1, 0, 0);
            break; /* app 1 opens a window here */
        case 5:
            T(vis(5));
            T(f(5)->w == 2988);
            T(focus == 5);
            press(K_q, HY);
            rushed = true;
            break; /* close it: macOS picks parked window 1 */
        case 6:
            T(!strcmp(status, "1 2 [3]") || !strcmp(status, "[3]"));
            T(!vis(1));
            T(focus == 0);
            {
                static int late;
                if (!late++) {
                    focus = 1;
                    ev(HC_FOCUS, 1, 0, 0);
                    goto wait;
                }
            }
            rushed = false;
            now += 1000;
            focus = 1;
            ev(HC_FOCUS, 1, 0, 0);
            break; /* Cmd-Tab to it */
        case 7:
            T(vis(1) && vis(2));
            T(focus == 1);
            T(!strcmp(status, "[1] 2"));
            press(K_s, HY | SH);
            break;
        case 8:
            T(!vis(1));
            T(focus != 1 && focus != 0);
            press(K_s, HY);
            break;
        case 9:
            T(vis(1) && vis(2));
            T(focus == 1);
            press(K_s, HY);
            break;
        case 10:
            T(!vis(1));
            press(K_1, HY);
            break;
        case 11:
            places = 0;
            ev(HC_SYNC, 0, 0, 0);
            ev(HC_FOCUS, 0, 0, 0);
            break;
        case 12:
            T(places == 0); /* nothing changed, nothing moves */
            f(2)->flags |= HC_UNMANAGED;
            focus = 4;
            ev(HC_SYNC, 0, 0, 0);
            break;
        case 13:
            T(focus == 4);
            f(2)->flags = 0;
            ev(HC_SYNC, 0, 0, 0);
            break;
        case 14:
            T(f(2)->w == 2988);
            strcpy(cmd, "exec touch /tmp/pwned");
            ev(HC_COMMAND, 0, 0, 0);
            break;
        case 15:
            strcpy(cmd, "workspace 2");
            ev(HC_COMMAND, 0, 0, 0);
            break;
        case 16:
            T(!strcmp(status, "1 [2]"));
            f(3)->x = 100;
            f(3)->y = 100;
            ev(HC_DRAG, 3, 0, 0);
            ev(HC_DROP, 3, 300, 300);
            break; /* drag 3 to the big display */
        case 17:
            T(f(3)->x < 3008);
            T(f(2)->w < 2988);
            T(focus == 3);
            ev(HC_RELOAD, 0, 0, 0);
            break;
        case 18:
            f(2)->minw = 2000;
            press(K_left, HY | CT);
            break; /* make 3 narrower, so 2 must take its tile again */
        case 19:
            T(f(2)->w == 2000);
            T(f(3)->w == 978);
            T(f(2)->x + 2000 + 10 == f(3)->x || f(3)->x + 978 + 10 == f(2)->x); /* no overlap */
            x2 = f(2)->x;
            x3 = f(3)->x;
            press(x3 < x2 ? K_right : K_left, HY | SH);
            break;
        case 20:
            T(f(2)->x != x2 && f(3)->x != x3 && f(2)->w == 2000);
            press(K_z, HY);
            break;
        case 21:
            T(f(2)->x == x2 && f(3)->x == x3);
            press(K_z, HY | SH);
            break;
        case 22:
            T(f(2)->x != x2);
            f(4)->x = 777;
            f(4)->w = 640;
            ev(HC_DROP, 4, 800, 300);
            break; /* drag the floating window */
        case 23:
            T(!strncmp(card, "Reviens", 7) || !strncmp(card, "C'est parti", 11) || !strncmp(card, "Change de work", 14));
            ev(HC_TOUR_END, 0, 0, 0);
            break;
        case 24:
            T(!*card);
            ev(HC_QUIT, 0, 0, 0);
            break;
        default:
            if (idle++) {
                printf("did not quit\n");
                exit(3);
            }
        }
        step++;
    wait:;
    }
    *o = q[0];
    memmove(q, q + 1, sizeof(HcEvent) * (--ql));
}
__attribute__((destructor)) static void end(void) {
    for (uint32_t i = 1; i < 5; i++) {
        W *w = f(i + shift);
        if (w) printf("WIN %u %g %g %g %g %d\n", i, w->x, w->y, w->w, w->h, w->parked);
    }
    printf("steps %d fails %d\n", step, fails);
}
