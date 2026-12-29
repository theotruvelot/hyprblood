/* What Blood sees of macOS. Coordinates have their origin at the top left of the main display. */
#pragma once
#include <stddef.h>
#include <stdint.h>

enum {
    HC_KEY = 1,      /* id: index of the bind */
    HC_SYNC = 2,     /* windows came or went */
    HC_FOCUS = 3,    /* id: 1 when another app was activated */
    HC_QUIT = 4,
    HC_RELOAD = 5,
    HC_DISPLAYS = 6,
    HC_COMMAND = 7,  /* text in hc_command */
    HC_DROP = 8,     /* id: window; x, y: the mouse */
    HC_DRAG = 9,     /* id: window */
    HC_MOUSE = 10,   /* x, y */
    HC_SETTLE = 11,  /* time to place new windows again */
    HC_TOUR = 12,    /* the menu asks for the tutorial */
    HC_TOUR_END = 13,
};

typedef struct { uint32_t kind, id; double x, y; } HcEvent;
typedef struct { uint32_t id, flags, was, pad; double x, y, w, h; } HcWindow;
typedef struct { uint32_t id, pad; double fx, fy, fw, fh, ax, ay, aw, ah; } HcDisplay;

#define HC_FLOAT 1u     /* a dialog, or a window with a fixed size */
#define HC_UNMANAGED 2u /* closed, minimized, hidden or in native full screen */
