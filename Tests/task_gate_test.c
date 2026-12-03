#include "../WDGTaskGate.h"
#include <assert.h>
#include <stdio.h>

int main(void) {
    WDGTaskGate g={0};
    assert(WDGTaskGateTick(&g,100,0)==WDGTickIdle);
    WDGTaskGateArm(&g,100,2);
    assert(WDGTaskGateTick(&g,99.99,0)==WDGTickWait && g.armed);
    assert(WDGTaskGateTick(&g,100,0)==WDGTickFire && !g.armed);
    assert(WDGTaskGateTick(&g,100.1,0)==WDGTickIdle);
    // Background/inactive no longer cancels: before due it simply waits.
    WDGTaskGateArm(&g,200,2);
    assert(WDGTaskGateTick(&g,199,1)==WDGTickWait && g.armed);
    // A paused (page-bound) task stays armed at due and fires once resumed.
    assert(WDGTaskGateTick(&g,200.5,1)==WDGTickPaused && g.armed);
    assert(WDGTaskGateTick(&g,201,0)==WDGTickFire && !g.armed);
    assert(WDGTaskGateTick(&g,201.1,0)==WDGTickIdle);
    // A paused task past its late limit expires instead of firing late.
    WDGTaskGateArm(&g,250,2);
    assert(WDGTaskGateTick(&g,252.5,1)==WDGTickExpired && !g.armed);
    WDGTaskGateArm(&g,300,2);WDGTaskGateCancel(&g);
    assert(WDGTaskGateTick(&g,300,0)==WDGTickIdle);
    WDGTaskGateArm(&g,400,2);
    assert(WDGTaskGateTick(&g,402.001,0)==WDGTickExpired && !g.armed);
    assert(WDGTaskGateTick(&g,403,0)==WDGTickIdle);
    WDGTaskGateArm(&g,500,2);
    assert(WDGTaskGateTick(&g,502,0)==WDGTickFire);
    // Woken after sleep 40 s late, still inside a 65 s cart window: fire now.
    WDGTaskGateArm(&g,600,65);
    assert(WDGTaskGateTick(&g,640,0)==WDGTickFire && !g.armed);
    WDGTaskGateArm(&g,700,65);
    assert(WDGTaskGateTick(&g,765.5,0)==WDGTickExpired);
    WDGTaskGateArm(&g,NAN,2);
    assert(WDGTaskGateTick(&g,600,0)==WDGTickExpired);
    WDGTaskGateArm(&g,700,2);
    assert(WDGTaskGateTick(&g,INFINITY,0)==WDGTickExpired);
    // A non-finite or negative late limit is treated as zero tolerance.
    WDGTaskGateArm(&g,750,NAN);
    assert(WDGTaskGateTick(&g,750,0)==WDGTickFire);
    WDGTaskGateArm(&g,760,-1);
    assert(WDGTaskGateTick(&g,760.01,0)==WDGTickExpired);
    // Replacement tasks only fire at the replacement date.
    WDGTaskGateArm(&g,800,2);WDGTaskGateCancel(&g);WDGTaskGateArm(&g,900,2);
    assert(WDGTaskGateTick(&g,800,0)==WDGTickWait);
    assert(WDGTaskGateTick(&g,900,0)==WDGTickFire);
    assert(WDGTaskGateTick(&g,900,0)==WDGTickIdle);
    assert(WDGActionIsInterface("preheatOnce"));
    assert(WDGActionIsInterface("serviceOnce"));
    assert(!WDGActionIsInterface("dryRun"));
    assert(!WDGActionIsInterface("reminder"));
    assert(!WDGActionIsInterface(NULL));
    puts("PASS: task gate (no background cancel, paused detail tasks, late-wake window) and routing");
    return 0;
}
