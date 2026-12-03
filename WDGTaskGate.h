#ifndef WDG_TASK_GATE_H
#define WDG_TASK_GATE_H
#include <math.h>
#include <string.h>
static inline int WDGActionIsInterface(const char *action) {
    return action && (!strcmp(action,"serviceOnce") || !strcmp(action,"preheatOnce"));
}

// Background, lock screen and sleep never cancel a task. `paused` is only used
// by page-bound tasks (detailOnce) that need the UI: the gate then stays armed
// and fires as soon as the App is active again, while still inside lateLimit.
typedef enum { WDGTickIdle, WDGTickWait, WDGTickFire, WDGTickPaused, WDGTickExpired } WDGTickDecision;
typedef struct { int armed; double dueAt; double lateLimit; } WDGTaskGate;
static inline void WDGTaskGateArm(WDGTaskGate *gate, double dueAt, double lateLimit) {
    gate->dueAt=dueAt;gate->lateLimit=(isfinite(lateLimit)&&lateLimit>0)?lateLimit:0;gate->armed=1;
}
static inline void WDGTaskGateCancel(WDGTaskGate *gate) {gate->armed=0;}
// Main-queue owner only. A due task is consumed before the caller dispatches any
// action, so another tick can never execute the same task for a second time.
// A late tick (the device slept or the App was suspended) still fires while it
// is inside lateLimit seconds after due.
static inline WDGTickDecision WDGTaskGateTick(WDGTaskGate *gate, double now, int paused) {
    if(!gate->armed)return WDGTickIdle;
    if(!isfinite(now)||!isfinite(gate->dueAt)){gate->armed=0;return WDGTickExpired;}
    if(now<gate->dueAt)return WDGTickWait;
    if(now-gate->dueAt>gate->lateLimit){gate->armed=0;return WDGTickExpired;}
    if(paused)return WDGTickPaused;
    gate->armed=0;
    return WDGTickFire;
}
#endif
