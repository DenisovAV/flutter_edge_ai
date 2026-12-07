//go:build darwin

package main

// The Apple discovery backend (design r2 §2): DNS-SD through the system's
// dns_sd C API (mDNSResponder), on iOS and macOS. With the service types
// listed in NSBonjourServices it needs no multicast entitlement (TN3179);
// the SDK's own driver sends raw multicast, which iOS refuses without it.
//
// Threading: every DNSServiceRef call runs on one serial dispatch queue
// (DNSServiceSetDispatchQueue), each DNSServiceRefDeallocate included, so
// no callback of a ref runs after its deallocation has returned. The
// callbacks only append an event to a C queue owned by the Go call that
// started the ref (Announce, Browse or the probe), which drains it on its
// own goroutine. The callbacks cannot call into Go: the library exports
// nothing but its C API (check_exports.py), and a //export would be one
// more exported symbol on macOS. Every ref is deallocated, and its event
// queue freed, before the Go call returns, also when its context ends.

/*
#include <dns_sd.h>
#include <dispatch/dispatch.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>

enum {
	ANY_EV_REGISTER = 1,
	ANY_EV_BROWSE = 2,
	ANY_EV_RESOLVE = 3,
	ANY_EV_ADDR = 4,
};

typedef struct any_dnssd_ev {
	struct any_dnssd_ev *next;
	uint64_t id;      // the ref this event belongs to
	int kind;         // ANY_EV_*
	uint32_t flags;
	uint32_t ifindex;
	int32_t err;
	char *name;       // browse: instance name
	char *host;       // resolve: host target
	uint16_t port;    // resolve: port, host byte order
	int is_v4;        // addr: ipv4 is set
	uint8_t ipv4[4];  // addr
} any_dnssd_ev;

// One per Go call: the events of every ref it started, in arrival order,
// at most max of them; a callback finding it full, or failing to allocate
// its event, drops the event and counts it (dropped), never waiting: it
// runs on the dispatch queue every ref of the process shares.
typedef struct {
	pthread_mutex_t mu;
	pthread_cond_t cv;
	any_dnssd_ev *head, *tail;
	int woken;
	size_t len, max;
	uint64_t dropped;
} any_dnssd_evq;

// A ref's callback context: its queue and id. Freed after the ref.
typedef struct {
	any_dnssd_evq *q;
	uint64_t id;
} any_dnssd_ctx;

static dispatch_queue_t any_dnssd_q;
static dispatch_once_t any_dnssd_q_once;

static void any_dnssd_q_init(void *unused) {
	(void)unused;
	any_dnssd_q = dispatch_queue_create("flutter_edge_ai_any.dns_sd", DISPATCH_QUEUE_SERIAL);
}

static dispatch_queue_t any_dnssd_queue(void) {
	dispatch_once_f(&any_dnssd_q_once, NULL, any_dnssd_q_init);
	return any_dnssd_q;
}

static any_dnssd_evq *any_dnssd_evq_new(size_t max) {
	any_dnssd_evq *q = calloc(1, sizeof(*q));
	if (q == NULL) return NULL;
	q->max = max;
	pthread_mutex_init(&q->mu, NULL);
	pthread_cond_init(&q->cv, NULL);
	return q;
}

static void any_dnssd_ev_free(any_dnssd_ev *e) {
	if (e == NULL) return;
	free(e->name);
	free(e->host);
	free(e);
}

// Only after every ref of q has been deallocated.
static void any_dnssd_evq_free(any_dnssd_evq *q) {
	if (q == NULL) return;
	any_dnssd_ev *e = q->head;
	while (e != NULL) {
		any_dnssd_ev *n = e->next;
		any_dnssd_ev_free(e);
		e = n;
	}
	pthread_cond_destroy(&q->cv);
	pthread_mutex_destroy(&q->mu);
	free(q);
}

// An event that could not be allocated (e NULL) or finds the queue full
// is dropped and counted, and the reader woken: it sees the count and
// ends its call (the SDK restarts the session).
static void any_dnssd_push(any_dnssd_ctx *c, any_dnssd_ev *e) {
	any_dnssd_evq *q = c->q;
	pthread_mutex_lock(&q->mu);
	if (e == NULL || q->len >= q->max) {
		q->dropped++;
		q->woken = 1;
		pthread_cond_signal(&q->cv);
		pthread_mutex_unlock(&q->mu);
		any_dnssd_ev_free(e);
		return;
	}
	e->id = c->id;
	q->len++;
	if (q->tail == NULL) q->head = e; else q->tail->next = e;
	q->tail = e;
	pthread_cond_signal(&q->cv);
	pthread_mutex_unlock(&q->mu);
}

// Blocks until an event (1, *out set; free it with any_dnssd_ev_free) or
// a wake with nothing queued (0).
static int any_dnssd_next(any_dnssd_evq *q, any_dnssd_ev **out) {
	pthread_mutex_lock(&q->mu);
	while (q->head == NULL && !q->woken) pthread_cond_wait(&q->cv, &q->mu);
	int r = 0;
	if (q->head != NULL) {
		*out = q->head;
		q->head = q->head->next;
		if (q->head == NULL) q->tail = NULL;
		q->len--;
		(*out)->next = NULL;
		r = 1;
	} else {
		q->woken = 0;
	}
	pthread_mutex_unlock(&q->mu);
	return r;
}

static uint64_t any_dnssd_evq_dropped(any_dnssd_evq *q) {
	pthread_mutex_lock(&q->mu);
	uint64_t n = q->dropped;
	pthread_mutex_unlock(&q->mu);
	return n;
}

// Tests: queues an event of kind with flags under id, as a callback would;
// kind 0 is a callback whose event could not be allocated.
static void any_dnssd_inject(any_dnssd_evq *q, uint64_t id, int kind, uint32_t flags) {
	any_dnssd_ctx c = {q, id};
	any_dnssd_ev *e = NULL;
	if (kind != 0) {
		e = calloc(1, sizeof(*e));
		if (e != NULL) {
			e->kind = kind;
			e->flags = flags;
		}
	}
	any_dnssd_push(&c, e);
}

static void any_dnssd_wake(any_dnssd_evq *q) {
	pthread_mutex_lock(&q->mu);
	q->woken = 1;
	pthread_cond_signal(&q->cv);
	pthread_mutex_unlock(&q->mu);
}

static any_dnssd_ev *any_dnssd_ev_new(int kind, DNSServiceFlags flags, uint32_t ifindex, DNSServiceErrorType err) {
	any_dnssd_ev *e = calloc(1, sizeof(*e));
	if (e == NULL) return NULL;
	e->kind = kind;
	e->flags = flags;
	e->ifindex = ifindex;
	e->err = err;
	return e;
}

static void DNSSD_API any_dnssd_register_cb(DNSServiceRef ref, DNSServiceFlags flags,
		DNSServiceErrorType err, const char *name, const char *type, const char *domain, void *ctx) {
	(void)ref; (void)name; (void)type; (void)domain;
	any_dnssd_push(ctx, any_dnssd_ev_new(ANY_EV_REGISTER, flags, 0, err));
}

static void DNSSD_API any_dnssd_browse_cb(DNSServiceRef ref, DNSServiceFlags flags, uint32_t ifindex,
		DNSServiceErrorType err, const char *name, const char *type, const char *domain, void *ctx) {
	(void)ref; (void)type; (void)domain;
	any_dnssd_ev *e = any_dnssd_ev_new(ANY_EV_BROWSE, flags, ifindex, err);
	if (e != NULL && name != NULL && (e->name = strdup(name)) == NULL) {
		any_dnssd_ev_free(e);
		e = NULL; // counted as dropped
	}
	any_dnssd_push(ctx, e);
}

static void DNSSD_API any_dnssd_resolve_cb(DNSServiceRef ref, DNSServiceFlags flags, uint32_t ifindex,
		DNSServiceErrorType err, const char *fullname, const char *host, uint16_t port,
		uint16_t txtlen, const unsigned char *txt, void *ctx) {
	(void)ref; (void)fullname; (void)txtlen; (void)txt;
	any_dnssd_ev *e = any_dnssd_ev_new(ANY_EV_RESOLVE, flags, ifindex, err);
	if (e != NULL && host != NULL && (e->host = strdup(host)) == NULL) {
		any_dnssd_ev_free(e);
		e = NULL; // counted as dropped
	}
	if (e != NULL) e->port = ntohs(port);
	any_dnssd_push(ctx, e);
}

static void DNSSD_API any_dnssd_addr_cb(DNSServiceRef ref, DNSServiceFlags flags, uint32_t ifindex,
		DNSServiceErrorType err, const char *host, const struct sockaddr *addr, uint32_t ttl, void *ctx) {
	(void)ref; (void)host; (void)ttl;
	any_dnssd_ev *e = any_dnssd_ev_new(ANY_EV_ADDR, flags, ifindex, err);
	if (e != NULL && err == kDNSServiceErr_NoError && addr != NULL && addr->sa_family == AF_INET) {
		const struct sockaddr_in *in = (const struct sockaddr_in *)addr;
		memcpy(e->ipv4, &in->sin_addr.s_addr, 4);
		e->is_v4 = 1;
	}
	any_dnssd_push(ctx, e);
}

typedef struct {
	int kind;
	any_dnssd_ctx *c;
	const char *name, *type, *domain, *host;
	uint16_t port;
	uint32_t ifindex;
	DNSServiceRef ref;
	DNSServiceErrorType err;
} any_dnssd_op;

// On the queue: creates the ref and schedules it on the queue.
static void any_dnssd_op_run(void *p) {
	any_dnssd_op *o = p;
	switch (o->kind) {
	case ANY_EV_REGISTER:
		// Interface 0 (every interface), no P2P, empty TXT, and never a
		// renamed instance: the instance is the peer id. The domain is
		// the caller's ("local."): NULL would add the wide-area domains
		// the host is configured for.
		o->err = DNSServiceRegister(&o->ref, kDNSServiceFlagsNoAutoRename, 0, o->name, o->type,
			o->domain, NULL, htons(o->port), 0, NULL, any_dnssd_register_cb, o->c);
		break;
	case ANY_EV_BROWSE:
		o->err = DNSServiceBrowse(&o->ref, 0, 0, o->type, o->domain, any_dnssd_browse_cb, o->c);
		break;
	case ANY_EV_RESOLVE:
		o->err = DNSServiceResolve(&o->ref, 0, o->ifindex, o->name, o->type, o->domain,
			any_dnssd_resolve_cb, o->c);
		break;
	case ANY_EV_ADDR:
		o->err = DNSServiceGetAddrInfo(&o->ref, 0, o->ifindex, kDNSServiceProtocol_IPv4, o->host,
			any_dnssd_addr_cb, o->c);
		break;
	default:
		o->err = kDNSServiceErr_BadParam;
	}
	if (o->err != kDNSServiceErr_NoError) {
		o->ref = NULL;
		return;
	}
	o->err = DNSServiceSetDispatchQueue(o->ref, any_dnssd_q);
	if (o->err != kDNSServiceErr_NoError) {
		DNSServiceRefDeallocate(o->ref);
		o->ref = NULL;
	}
}

// Starts one ref whose events go to q under id. On success *out_ref and
// *out_ctx are set; release them with any_dnssd_stop.
static DNSServiceErrorType any_dnssd_start(int kind, any_dnssd_evq *q, uint64_t id,
		const char *name, const char *type, const char *domain, const char *host,
		uint16_t port, uint32_t ifindex, DNSServiceRef *out_ref, any_dnssd_ctx **out_ctx) {
	any_dnssd_ctx *c = malloc(sizeof(*c));
	if (c == NULL) return kDNSServiceErr_NoMemory;
	c->q = q;
	c->id = id;
	any_dnssd_op o = {kind, c, name, type, domain, host, port, ifindex, NULL, 0};
	dispatch_sync_f(any_dnssd_queue(), &o, any_dnssd_op_run);
	if (o.err != kDNSServiceErr_NoError) {
		free(c);
		return o.err;
	}
	*out_ref = o.ref;
	*out_ctx = c;
	return kDNSServiceErr_NoError;
}

static void any_dnssd_dealloc_run(void *p) { DNSServiceRefDeallocate((DNSServiceRef)p); }

// Deallocates the ref on the queue: no callback of it runs afterwards.
static void any_dnssd_stop(DNSServiceRef ref, any_dnssd_ctx *c) {
	if (ref != NULL) dispatch_sync_f(any_dnssd_queue(), ref, any_dnssd_dealloc_run);
	free(c);
}
*/
import "C"

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unsafe"

	sdkp2p "github.com/anyproto/any-sync-sdk/p2p"
)

const defaultServiceType = "_any._tcp"

// dnssdDomain is the only domain registered, browsed and resolved in:
// link-local multicast DNS, never a wide-area (unicast) DNS-SD domain.
const dnssdDomain = "local."

// dns_sd error codes this driver tells apart (dns_sd.h).
const (
	dnssdNoError           = 0
	dnssdNameConflict      = -65548
	dnssdNoAuth            = -65555
	dnssdServiceNotRunning = -65563
	dnssdDefunct           = -65569 // kDNSServiceErr_DefunctConnection
	dnssdPolicyDenied      = -65570

	dnssdFlagAdd = 0x2 // kDNSServiceFlagsAdd
)

// Timing knobs, overridable in tests.
var (
	// dnssdConflictRetry: after a NameConflict (an older registration of
	// this peer still alive, typically the app's previous instance) the
	// next attempt waits this long. Never a renamed instance.
	dnssdConflictRetry = 5 * time.Second
	// dnssdProbeTimeout bounds one possibility probe.
	dnssdProbeTimeout = 3 * time.Second
)

// probeInstancePrefix names the probe's short-lived registration. No peer
// id starts with it (base58 has no '-'); Browse ignores it, and so does our
// mdns driver. A Linux or Windows peer on the SDK's own driver does see it,
// for about a second, and dials it: a dial to an id that is not a peer
// fails fast and is forgotten.
const probeInstancePrefix = "any-probe-"

func platformDiscoveryName() string { return "dns_sd" }

func platformInstallDiscovery() {
	sdkp2p.SetDriverFactory(func() sdkp2p.Driver { return &dnssdDriver{} })
	sdkp2p.SetPossibilityProbe(dnssdProbe)
}

func init() { discoveryAccountHook = probeTypeOpening }

var serviceTypeRe = regexp.MustCompile(`^_[a-z0-9-]{1,15}\._tcp$`)

// platformCheckServiceName refuses a service type this backend cannot
// serve (nor NSBonjourServices list): `_<1-15 of [a-z0-9-]>._tcp`. Empty
// means the default, _any._tcp.
func platformCheckServiceName(name string) error {
	if name != "" && !serviceTypeRe.MatchString(name) {
		return fmt.Errorf("%q is not a DNS-SD service type of the form _<1-15 characters of a-z, 0-9, ->._tcp", name)
	}
	return nil
}

// dnssdState is process-wide: the accounts of a process share the app's
// Local Network grant and its NSBonjourServices.
var dnssdState struct {
	mu sync.Mutex
	// probeTypes counts the accounts open (or opening) with p2p on, per
	// service type: the possibility probe registers each of these types.
	probeTypes map[string]int
	verdict    string // the last probe's verdict
	// lastErr: the most recent dns_sd error since the last probe that said
	// possible (the SDK probes before every session); every error
	// overwrites it.
	lastErr string
	// errGen counts the writes of lastErr: a probe clears lastErr only
	// when none happened while it ran (an error another account's session
	// noted meanwhile is newer than the probe's start).
	errGen uint64
}

// probeTypeOpening is discoveryAccountHook: it counts an account opening
// with p2p on under its service type until the release.
func probeTypeOpening(name string) (release func()) {
	if name == "" {
		name = defaultServiceType
	}
	dnssdState.mu.Lock()
	if dnssdState.probeTypes == nil {
		dnssdState.probeTypes = map[string]int{}
	}
	dnssdState.probeTypes[name]++
	dnssdState.mu.Unlock()
	var once sync.Once
	return func() {
		once.Do(func() {
			dnssdState.mu.Lock()
			if dnssdState.probeTypes[name]--; dnssdState.probeTypes[name] <= 0 {
				delete(dnssdState.probeTypes, name)
			}
			dnssdState.mu.Unlock()
		})
	}
}

// currentProbeTypes is the sorted set the probe checks; the default type
// when no account is counted (a probe outside an account: tests).
func currentProbeTypes() []string {
	dnssdState.mu.Lock()
	defer dnssdState.mu.Unlock()
	if len(dnssdState.probeTypes) == 0 {
		return []string{defaultServiceType}
	}
	types := make([]string, 0, len(dnssdState.probeTypes))
	for t := range dnssdState.probeTypes {
		types = append(types, t)
	}
	sort.Strings(types)
	return types
}

// platformDiscoveryInfo adds to info().p2p, each only once set, all
// process-wide: "probe", the last possibility probe's verdict (possible,
// restricted, nointerfaces, unknown), "driverError", the most recent
// dns_sd error since the last probe that said possible (except one
// written while that probe ran), "dropped", the
// sightings and addresses a browse refused or evicted for its bounds, and
// "droppedEvents", the dns_sd events dropped because their queue was full.
func platformDiscoveryInfo() map[string]any {
	dnssdState.mu.Lock()
	defer dnssdState.mu.Unlock()
	m := map[string]any{}
	if dnssdState.verdict != "" {
		m["probe"] = dnssdState.verdict
	}
	if dnssdState.lastErr != "" {
		m["driverError"] = dnssdState.lastErr
	}
	if n := dnssdDropped.Load(); n > 0 {
		m["dropped"] = int(n)
	}
	if n := dnssdDroppedEvents.Load(); n > 0 {
		m["droppedEvents"] = int(n)
	}
	if len(m) == 0 {
		return nil
	}
	return m
}

func noteDriverError(err error) {
	dnssdState.mu.Lock()
	setDriverErrorLocked(err)
	dnssdState.mu.Unlock()
}

// setDriverErrorLocked is the one place an error is written to
// driverError: it overwrites the field and counts the write, so a probe
// running meanwhile does not clear it. The only other write is a clean
// probe's clear, which is not counted. dnssdState.mu is held.
func setDriverErrorLocked(err error) {
	dnssdState.lastErr = err.Error()
	dnssdState.errGen++
}

// dnssdError is a dns_sd failure: op names the call, typ the service type.
type dnssdError struct {
	code int32
	op   string
	typ  string
}

func (e *dnssdError) Error() string {
	switch e.code {
	case dnssdNoAuth:
		return fmt.Sprintf("dns_sd %s %s: not authorized (NoAuth): add %q to NSBonjourServices in the app's Info.plist", e.op, e.typ, e.typ)
	case dnssdPolicyDenied:
		return fmt.Sprintf("dns_sd %s %s: local network access denied (PolicyDenied): the user can allow it in Settings, Privacy & Security, Local Network", e.op, e.typ)
	case dnssdServiceNotRunning:
		return fmt.Sprintf("dns_sd %s %s: mDNSResponder is not running (ServiceNotRunning)", e.op, e.typ)
	case dnssdDefunct:
		return fmt.Sprintf("dns_sd %s %s: the connection to mDNSResponder is defunct", e.op, e.typ)
	case dnssdNameConflict:
		return fmt.Sprintf("dns_sd %s %s: the instance name is registered elsewhere (NameConflict)", e.op, e.typ)
	}
	return fmt.Sprintf("dns_sd %s %s: error %d", e.op, e.typ, e.code)
}

func newDnssdError(code int32, op, typ string) *dnssdError {
	return &dnssdError{code: code, op: op, typ: typ}
}

// possibilityFor is the probe's verdict on a dns_sd error code.
func possibilityFor(code int32) sdkp2p.Possibility {
	switch code {
	case dnssdNoError:
		return sdkp2p.PossibilityPossible
	case dnssdPolicyDenied, dnssdNoAuth:
		return sdkp2p.PossibilityRestricted
	}
	return sdkp2p.PossibilityUnknown
}

// evq is one Go call's C event queue and the refs started on it. Used by
// one goroutine.
type evq struct {
	q      *C.any_dnssd_evq
	nextId uint64
	refs   map[uint64]dnssdRef
	stop   func() bool
	woke   chan struct{} // closed once the wake closure is done with q
	freed  atomic.Bool   // set by close, before the queue is freed

	// wakeAfter's timer: its closure wakes q under timerMu, and close
	// sets timerClosed under it first, so it never wakes a freed queue.
	timerMu     sync.Mutex
	timer       *time.Timer // armed, not yet fired
	timerDue    time.Time   // when timer fires
	timerGen    uint64      // the armed timer's generation
	timerClosed bool
}

type dnssdRef struct {
	ref C.DNSServiceRef
	ctx *C.any_dnssd_ctx
}

// dnssdEvent is a C event copied into Go.
type dnssdEvent struct {
	woken   bool // no event: a wakeAfter came due
	id      uint64
	kind    int
	flags   uint32
	ifIndex uint32
	err     int32
	name    string
	host    string
	port    int
	ipv4    net.IP
}

// evqMaxEvents bounds each event queue (tests lower it).
var evqMaxEvents = 1024

func newEvq(ctx context.Context) (*evq, error) {
	q := C.any_dnssd_evq_new(C.size_t(evqMaxEvents))
	if q == nil {
		return nil, errors.New("dns_sd: out of memory")
	}
	dnssdLive.queues.Add(1)
	e := &evq{q: q, refs: map[uint64]dnssdRef{}}
	e.woke = make(chan struct{})
	e.stop = context.AfterFunc(ctx, func() {
		defer close(e.woke)
		if evqWakeDelay > 0 {
			time.Sleep(evqWakeDelay)
		}
		if e.freed.Load() {
			// close freed the queue under us: what close's wait prevents.
			dnssdLive.wakesAfterFree.Add(1)
			return
		}
		C.any_dnssd_wake(q)
	})
	return e, nil
}

const (
	evRegister = int(C.ANY_EV_REGISTER)
	evBrowse   = int(C.ANY_EV_BROWSE)
	evResolve  = int(C.ANY_EV_RESOLVE)
	evAddr     = int(C.ANY_EV_ADDR)
)

// start begins one ref; its events carry the returned id. A non-zero code
// is dns_sd's error and no ref was made.
func (e *evq) start(kind int, name, typ, domain, host string, port int, ifIndex uint32) (uint64, int32) {
	var cs []*C.char
	str := func(s string) *C.char {
		if s == "" {
			return nil
		}
		p := C.CString(s)
		cs = append(cs, p)
		return p
	}
	defer func() {
		for _, p := range cs {
			C.free(unsafe.Pointer(p))
		}
	}()
	if startObserver != nil {
		startObserver(kind, domain)
	}
	e.nextId++
	id := e.nextId
	var r dnssdRef
	code := C.any_dnssd_start(C.int(kind), e.q, C.uint64_t(id), str(name), str(typ), str(domain), str(host),
		C.uint16_t(port), C.uint32_t(ifIndex), &r.ref, &r.ctx)
	if code != 0 {
		return 0, int32(code)
	}
	e.refs[id] = r
	dnssdLive.refs.Add(1)
	return id, 0
}

// release deallocates one ref on the dispatch queue. Events it queued
// before may still be read: callers ignore ids they no longer know.
func (e *evq) release(id uint64) {
	if r, ok := e.refs[id]; ok {
		delete(e.refs, id)
		C.any_dnssd_stop(r.ref, r.ctx)
		dnssdLive.refs.Add(-1)
	}
}

// close deallocates every ref, then frees the queue.
//
// When the context is already done, the wake closure has started (or is
// about to) and may still touch q: close waits for it before freeing.
func (e *evq) close() {
	e.timerMu.Lock()
	e.timerClosed = true
	if e.timer != nil {
		e.timer.Stop()
		e.timer = nil
	}
	e.timerMu.Unlock()
	if !e.stop() {
		<-e.woke
	}
	for id := range e.refs {
		e.release(id)
	}
	dnssdDroppedEvents.Add(int64(C.any_dnssd_evq_dropped(e.q)))
	e.freed.Store(true)
	C.any_dnssd_evq_free(e.q)
	e.q = nil
	dnssdLive.queues.Add(-1)
}

// wakeAfter makes next return a woken event after d, unless one is
// already due by then: one timer, at the earliest time asked for. The
// reader re-arms what it still needs after each wake.
func (e *evq) wakeAfter(d time.Duration) {
	e.timerMu.Lock()
	defer e.timerMu.Unlock()
	if e.timerClosed {
		return
	}
	due := time.Now().Add(d)
	if e.timer != nil {
		if !e.timerDue.After(due) {
			return
		}
		if !e.timer.Stop() {
			return // firing now, sooner still
		}
	}
	e.timerGen++
	gen := e.timerGen
	q, delay := e.q, evqWakeDelay
	e.timerDue = due
	e.timer = time.AfterFunc(d, func() {
		if delay > 0 {
			time.Sleep(delay)
		}
		e.timerMu.Lock()
		defer e.timerMu.Unlock()
		if e.timerGen == gen {
			e.timer = nil
		}
		if !e.timerClosed {
			C.any_dnssd_wake(q)
		}
	})
}

// droppedEvents is how many events the queue has dropped so far (full,
// or not allocated).
func (e *evq) droppedEvents() uint64 { return uint64(C.any_dnssd_evq_dropped(e.q)) }

// dropError is the error ending a call whose queue dropped an event, nil
// while it has dropped none.
func (e *evq) dropError(op, typ string) error {
	if n := e.droppedEvents(); n > 0 {
		return fmt.Errorf("dns_sd %s %s: %d events dropped (the event queue was full or out of memory)", op, typ, n)
	}
	return nil
}

// inject queues an empty event of kind under id (tests).
func (e *evq) inject(id uint64, kind int) { e.injectFlags(id, kind, 0) }

// injectFlags queues an event of kind with flags under id (tests).
func (e *evq) injectFlags(id uint64, kind int, flags uint32) {
	C.any_dnssd_inject(e.q, C.uint64_t(id), C.int(kind), C.uint32_t(flags))
}

// next blocks for the next event, or a wakeAfter (an event with woken
// set); false once ctx is done.
func (e *evq) next(ctx context.Context) (dnssdEvent, bool) {
	for {
		if ctx.Err() != nil {
			return dnssdEvent{}, false
		}
		var ce *C.any_dnssd_ev
		if C.any_dnssd_next(e.q, &ce) == 0 {
			if ctx.Err() != nil {
				return dnssdEvent{}, false
			}
			return dnssdEvent{woken: true}, true
		}
		ev := dnssdEvent{
			id:      uint64(ce.id),
			kind:    int(ce.kind),
			flags:   uint32(ce.flags),
			ifIndex: uint32(ce.ifindex),
			err:     int32(ce.err),
			port:    int(ce.port),
		}
		if ce.name != nil {
			ev.name = C.GoString(ce.name)
		}
		if ce.host != nil {
			ev.host = C.GoString(ce.host)
		}
		if ce.is_v4 != 0 {
			ev.ipv4 = net.IPv4(byte(ce.ipv4[0]), byte(ce.ipv4[1]), byte(ce.ipv4[2]), byte(ce.ipv4[3])).To4()
		}
		C.any_dnssd_ev_free(ce)
		return ev, true
	}
}

// evqWakeDelay delays the wake closures, the context's and wakeAfter's
// (tests widen the race with it).
var evqWakeDelay time.Duration

// startObserver, when set (tests), sees each ref's kind and domain.
var startObserver func(kind int, domain string)

// Bounds on what one Browse holds, whatever the LAN announces (as the mdns
// browser's): at most dnssdMaxSightings sightings, a newcomer past it
// evicting the oldest one still without an address, else the oldest; one
// host holds at most dnssdMaxPerHost of them (dns_sd does not say which
// address an answer came from, so the resolved host stands for it); a
// sighting keeps at most dnssdMaxAddrs IPv4 addresses. Each refusal or
// eviction counts in dnssdDropped. dns_sd reports an instance (and an
// address) once per browse (query), so what was refused would not come
// back: while a Browse has refused or evicted anything it restarts its
// browse every dnssdBrowseRestart (and the address query of a sighting
// that refused an address), and drops the sightings the new browse does
// not report again within dnssdRestartConfirm (their Remove may have come
// between the two browses).
const (
	dnssdMaxSightings = 64
	dnssdMaxPerHost   = 8
	dnssdMaxAddrs     = 8
)

// Overridable in tests.
var (
	dnssdBrowseRestart  = 5 * time.Minute
	dnssdRestartConfirm = 10 * time.Second
)

// dnssdDropped (sightings and addresses past the bounds) and
// dnssdDroppedEvents (events a full queue dropped) are process-wide
// counters, info().p2p.dropped and .droppedEvents.
var dnssdDropped, dnssdDroppedEvents atomic.Int64

// dnssdLive counts the refs and event queues not yet released, across
// every driver call (tests check both return to zero after a cancel).
var dnssdLive struct {
	refs, queues atomic.Int64
	// wakesAfterFree counts wake closures that found their queue freed
	// (must stay zero; tests check it).
	wakesAfterFree atomic.Int64
}

// dnssdDriver is one SDK instance's driver (the factory makes one per
// instance). self, the peer id its Announce registers, is ignored by its
// Browse.
type dnssdDriver struct {
	mu        sync.Mutex
	self      string
	conflicts int // NameConflict answers so far
}

func (d *dnssdDriver) selfId() string {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.self
}

func (d *dnssdDriver) conflictCount() int {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.conflicts
}

// Announce registers the peer until ctx is done. A NameConflict is
// retried after dnssdConflictRetry under the same name; ServiceNotRunning,
// Defunct and any other error end it, and the SDK restarts the session.
func (d *dnssdDriver) Announce(ctx context.Context, a sdkp2p.Announcement) error {
	d.mu.Lock()
	d.self = a.PeerId
	d.mu.Unlock()
	for {
		err := registerOnce(ctx, a)
		if err == nil {
			return nil
		}
		// driverError until the next clean probe: a registration that
		// succeeds later does not clear it.
		noteDriverError(err)
		var de *dnssdError
		if !errors.As(err, &de) || de.code != dnssdNameConflict {
			return err
		}
		d.mu.Lock()
		d.conflicts++
		d.mu.Unlock()
		t := time.NewTimer(dnssdConflictRetry)
		select {
		case <-ctx.Done():
			t.Stop()
			return nil
		case <-t.C:
		}
	}
}

// registerOnce holds one registration until ctx is done (nil) or dns_sd
// reports an error.
func registerOnce(ctx context.Context, a sdkp2p.Announcement) error {
	q, err := evqHook(ctx)
	if err != nil {
		return fmt.Errorf("dns_sd register %s: %w", a.ServiceType, err)
	}
	defer q.close()
	if _, code := q.start(evRegister, a.PeerId, a.ServiceType, dnssdDomain, "", a.Port, 0); code != 0 {
		return newDnssdError(code, "register", a.ServiceType)
	}
	return readRegister(ctx, q, a.ServiceType)
}

// readRegister reads a registration's events until ctx is done (nil), an
// error, or a dropped event (it may have been a NameConflict: the error
// ends the registration and the SDK restarts the session). An Add (the
// registration done) changes nothing: driverError is cleared only by a
// clean probe.
func readRegister(ctx context.Context, q *evq, typ string) error {
	for {
		ev, ok := q.next(ctx)
		if !ok {
			return nil
		}
		if err := q.dropError("register", typ); err != nil {
			return err
		}
		if ev.err != dnssdNoError {
			return newDnssdError(ev.err, "register", typ)
		}
	}
}

// peerKey is one sighting: an instance on one interface.
type peerKey struct {
	name    string
	ifIndex uint32
}

type sighting struct {
	seq       uint64 // order of arrival
	resolveId uint64 // the resolve, kept for the sighting's life
	addrId    uint64 // the host's IPv4 addresses, once resolved
	host      string
	port      int
	ips       map[string]bool // IPv4
	// unconfirmed: not reported again by the browse since its restart;
	// addrsDropped: an address was refused for the bound.
	unconfirmed, addrsDropped bool
	// refreshing: the address query restarted with the browse, whose
	// answers (fresh) replace ips when the restart's confirmation window
	// ends; until then ips, as last reported, stands.
	refreshing bool
	fresh      map[string]bool
	// retryAt: when retry starts again the queries that failed; backoff:
	// the delay after the next failure (0: dnssdStartRetry).
	retryAt time.Time
	backoff time.Duration
}

// Browse watches serviceType until ctx is done. Each instance seen is
// resolved (host, port) on the interface it was seen on, and its host's
// IPv4 addresses are followed; the resolve stays open, so a peer that
// comes back under its name on another port (mDNSResponder may report no
// Remove and Add in between for a registration on this host) is followed; found reports the instance's ip:port list
// whenever it changes, lost once the instance has gone from every
// interface. The driver's own instance and probe instances are ignored.
// A browse error ends it (ServiceNotRunning, Defunct, PolicyDenied,
// NoAuth, …); a resolve or address error releases that query, which is
// started again after dnssdStartRetry, doubling to dnssdRetryMax while it
// keeps failing.
func (d *dnssdDriver) Browse(ctx context.Context, serviceType string, found func(sdkp2p.DiscoveredPeer), lost func(peerId string)) error {
	q, err := evqHook(ctx)
	if err != nil {
		err = fmt.Errorf("dns_sd browse %s: %w", serviceType, err)
		noteDriverError(err)
		return err
	}
	defer q.close()
	browseId, code := q.start(evBrowse, "", serviceType, dnssdDomain, "", 0, 0)
	if code != 0 {
		err := newDnssdError(code, "browse", serviceType)
		noteDriverError(err)
		return err
	}
	b := &browser{q: q, typ: serviceType, found: found, lost: lost,
		sightings: map[peerKey]*sighting{}, byRef: map[uint64]peerKey{}, reported: map[string]string{}}
	return b.run(ctx, q, browseId, d.selfId)
}

// run reads q's events until ctx is done or the browse ends.
func (b *browser) run(ctx context.Context, q *evq, browseId uint64, selfId func() string) error {
	b.browseId = browseId
	for {
		ev, ok := q.next(ctx)
		if !ok {
			return nil
		}
		if err := q.dropError("browse", b.typ); err != nil {
			// An add or remove may be among them: start again from a
			// fresh browse (the SDK restarts the session).
			noteDriverError(err)
			return err
		}
		if ev.woken {
			if err := b.onWake(); err != nil {
				return err
			}
			continue
		}
		if ev.id != b.browseId {
			b.onRefEvent(ev)
			continue
		}
		if ev.name != "" && ev.name == selfId() {
			continue
		}
		if err := b.onBrowseEvent(ev); err != nil {
			return err
		}
	}
}

// onBrowseEvent handles one event of the browse ref: an error ends the
// browse, an Add starts (or confirms) a sighting, a Remove drops it.
func (b *browser) onBrowseEvent(ev dnssdEvent) error {
	if ev.err != dnssdNoError {
		err := newDnssdError(ev.err, "browse", b.typ)
		noteDriverError(err)
		return err
	}
	if ev.name == "" || strings.HasPrefix(ev.name, probeInstancePrefix) {
		return nil
	}
	k := peerKey{ev.name, ev.ifIndex}
	if ev.flags&dnssdFlagAdd != 0 {
		b.add(k)
	} else {
		b.drop(k)
		b.report(k.name)
	}
	return nil
}

// refStarter is what a browser needs of its event queue (*evq; tests
// fake it).
type refStarter interface {
	start(kind int, name, typ, domain, host string, port int, ifIndex uint32) (uint64, int32)
	release(id uint64)
	wakeAfter(d time.Duration)
}

// dnssdStartRetry: a sighting whose resolve or address query could not
// start, or failed, is tried again this long after, the delay doubling at
// each failure up to dnssdRetryMax and reset by an answer (overridable in
// tests).
var (
	dnssdStartRetry = time.Second
	dnssdRetryMax   = time.Minute
)

type browser struct {
	q         refStarter
	browseId  uint64
	now       func() time.Time // nil: time.Now (tests set it)
	seq       uint64
	typ       string
	found     func(sdkp2p.DiscoveredPeer)
	lost      func(string)
	sightings map[peerKey]*sighting
	byRef     map[uint64]peerKey
	reported  map[string]string // instance → the address list last reported
	// restartAt: when the browse restarts, set by the first refusal or
	// eviction since the last restart; confirmBy: when the sightings the
	// restarted browse has not reported again are dropped.
	restartAt, confirmBy time.Time
}

func (b *browser) clock() time.Time {
	if b.now != nil {
		return b.now()
	}
	return time.Now()
}

// noteQueryError notes a resolve or address query error in driverError,
// at every failure: a retry failing the same way after another error
// shows it again. (Apple writes no discovery log line, so there is no
// line to keep to once per text.)
func (b *browser) noteQueryError(err error) {
	noteDriverError(err)
}

// failed schedules s's retry after its backoff, and doubles the backoff.
func (b *browser) failed(s *sighting) {
	d := s.backoff
	if d <= 0 {
		d = dnssdStartRetry
	}
	s.retryAt = b.clock().Add(d)
	s.backoff = min(2*d, dnssdRetryMax)
	b.q.wakeAfter(d)
}

// noteDrop counts one refusal or eviction and schedules the restart that
// brings it back.
func (b *browser) noteDrop() {
	dnssdDropped.Add(1)
	if b.restartAt.IsZero() {
		b.restartAt = b.clock().Add(dnssdBrowseRestart)
		b.q.wakeAfter(dnssdBrowseRestart)
	}
}

// onWake runs what a wakeAfter came for: the sightings left unconfirmed by
// a restart, the restart, the queries that could not start; then asks for
// the next wake still needed. An error (the new browse refused) ends the
// browse.
func (b *browser) onWake() error {
	now := b.clock()
	if !b.confirmBy.IsZero() && !now.Before(b.confirmBy) {
		b.confirmBy = time.Time{}
		for k, s := range b.sightings {
			if s.unconfirmed {
				b.drop(k)
				b.report(k.name)
			}
		}
		for k, s := range b.sightings {
			if s.refreshing {
				b.endRefresh(k, s)
			}
		}
	}
	if !b.restartAt.IsZero() && !now.Before(b.restartAt) {
		if err := b.restartBrowse(now); err != nil {
			return err
		}
	}
	b.retry()
	for _, at := range []time.Time{b.restartAt, b.confirmBy} {
		if !at.IsZero() {
			b.q.wakeAfter(max(at.Sub(now), 0))
		}
	}
	return nil
}

// restartBrowse replaces the browse ref with a new one, which reports
// every instance present again, and restarts the address query of each
// sighting that refused an address (retry starts it), keeping its
// addresses until the confirmation window ends (endRefresh).
func (b *browser) restartBrowse(now time.Time) error {
	b.q.release(b.browseId)
	id, code := b.q.start(evBrowse, "", b.typ, dnssdDomain, "", 0, 0)
	if code != 0 {
		b.browseId = 0
		err := newDnssdError(code, "browse", b.typ)
		noteDriverError(err)
		return err
	}
	b.browseId = id
	b.restartAt = time.Time{}
	b.confirmBy = now.Add(dnssdRestartConfirm)
	for _, s := range b.sightings {
		s.unconfirmed = true
		if s.addrsDropped {
			s.addrsDropped = false
			if s.addrId != 0 {
				b.q.release(s.addrId)
				delete(b.byRef, s.addrId)
				s.addrId = 0
			}
			s.refreshing, s.fresh = true, map[string]bool{}
		}
	}
	return nil
}

// endRefresh replaces s's addresses with what its restarted address query
// answered, reporting the instance when that differs (lost when it
// answered nothing). A query that is not running (it could not start, or
// failed) has answered for nothing: the addresses stay.
func (b *browser) endRefresh(k peerKey, s *sighting) {
	if s.addrId != 0 {
		s.ips = s.fresh
	}
	s.refreshing, s.fresh = false, nil
	b.report(k.name)
}

func (b *browser) add(k peerKey) {
	if s, ok := b.sightings[k]; ok {
		s.unconfirmed = false
		return
	}
	if len(b.sightings) >= dnssdMaxSightings {
		b.evict()
	}
	b.seq++
	s := &sighting{seq: b.seq, ips: map[string]bool{}}
	b.sightings[k] = s
	if !b.startResolve(k, s) {
		b.failed(s)
	}
}

// startResolve starts k's resolve; false when dns_sd refused (the error
// noted; the caller schedules the retry).
func (b *browser) startResolve(k peerKey, s *sighting) bool {
	id, code := b.q.start(evResolve, k.name, b.typ, dnssdDomain, "", 0, k.ifIndex)
	if code != 0 {
		b.noteQueryError(newDnssdError(code, "resolve", b.typ))
		return false
	}
	s.resolveId = id
	b.byRef[id] = k
	return true
}

// startAddr starts the query of s.host's IPv4 addresses, as startResolve.
func (b *browser) startAddr(k peerKey, s *sighting) bool {
	id, code := b.q.start(evAddr, "", "", "", s.host, 0, k.ifIndex)
	if code != 0 {
		b.noteQueryError(newDnssdError(code, "getaddrinfo", b.typ))
		return false
	}
	s.addrId = id
	b.byRef[id] = k
	return true
}

// retry starts again each resolve and address query that could not
// start or failed, once its sighting's retry is due, and comes back when
// the next one is: a sighting never waits for an event that will not
// come.
func (b *browser) retry() {
	now := b.clock()
	var next time.Duration
	for k, s := range b.sightings {
		if s.resolveId != 0 && (s.host == "" || s.addrId != 0) {
			continue
		}
		if now.Before(s.retryAt) {
			if d := s.retryAt.Sub(now); next == 0 || d < next {
				next = d
			}
			continue
		}
		if (s.resolveId == 0 && !b.startResolve(k, s)) || (s.host != "" && s.addrId == 0 && !b.startAddr(k, s)) {
			b.failed(s)
		}
	}
	if next > 0 {
		b.q.wakeAfter(next)
	}
}

// evict makes room for one sighting: the oldest without an address, else
// the oldest.
func (b *browser) evict() {
	var victim peerKey
	var vs *sighting
	for _, unresolvedOnly := range []bool{true, false} {
		for k, s := range b.sightings {
			if unresolvedOnly && len(s.ips) > 0 {
				continue
			}
			if vs == nil || s.seq < vs.seq {
				victim, vs = k, s
			}
		}
		if vs != nil {
			break
		}
	}
	if vs == nil {
		return
	}
	b.noteDrop()
	b.drop(victim)
	b.report(victim.name)
}

// onHost counts the sightings other than k resolved to host.
func (b *browser) onHost(host string, k peerKey) int {
	n := 0
	for o, s := range b.sightings {
		if o != k && strings.EqualFold(s.host, host) {
			n++
		}
	}
	return n
}

func (b *browser) drop(k peerKey) {
	s, ok := b.sightings[k]
	if !ok {
		return
	}
	for _, id := range []uint64{s.resolveId, s.addrId} {
		if id != 0 {
			b.q.release(id)
			delete(b.byRef, id)
		}
	}
	delete(b.sightings, k)
}

func (b *browser) onRefEvent(ev dnssdEvent) {
	k, ok := b.byRef[ev.id]
	if !ok {
		return // a released ref's late event
	}
	s := b.sightings[k]
	if ev.err != dnssdNoError {
		op := "resolve"
		if ev.kind == evAddr {
			op = "getaddrinfo"
		}
		b.noteQueryError(newDnssdError(ev.err, op, b.typ))
		// The ref is dead, not the instance: release it and start it
		// again after the sighting's backoff (retry), keeping what it
		// reported.
		b.q.release(ev.id)
		delete(b.byRef, ev.id)
		if ev.id == s.resolveId {
			s.resolveId = 0
		} else if ev.id == s.addrId {
			s.addrId = 0
		}
		b.failed(s)
		return
	}
	switch ev.kind {
	case evResolve:
		if ev.host == "" {
			return
		}
		if ev.host != s.host && b.onHost(ev.host, k) >= dnssdMaxPerHost {
			b.noteDrop()
			b.drop(k)
			b.report(k.name)
			return
		}
		s.port = ev.port
		s.backoff = 0 // an answer
		if ev.host != s.host {
			// A new host: follow its addresses instead.
			if s.addrId != 0 {
				b.q.release(s.addrId)
				delete(b.byRef, s.addrId)
				s.addrId = 0
			}
			s.host = ev.host
			s.ips = map[string]bool{}
			s.refreshing, s.fresh = false, nil
			if !b.startAddr(k, s) {
				b.failed(s)
			}
		}
		b.report(k.name)
	case evAddr:
		if ev.ipv4 == nil {
			return
		}
		ips := s.ips
		if s.refreshing {
			ips = s.fresh // reported at the window's end
		}
		if ev.flags&dnssdFlagAdd != 0 {
			ip := ev.ipv4.String()
			if !ips[ip] && len(ips) >= dnssdMaxAddrs {
				s.addrsDropped = true
				b.noteDrop()
				return
			}
			ips[ip] = true
			s.backoff = 0
		} else {
			delete(ips, ev.ipv4.String())
		}
		b.report(k.name) // no change while refreshing: ips stands
	}
}

// report tells the SDK what changed for one instance: found with its
// sorted address list when that changed and is not empty, lost when an
// instance reported before has no sighting left or no address left (it
// is found again when an address comes back).
func (b *browser) report(name string) {
	seen := false
	set := map[string]bool{}
	for k, s := range b.sightings {
		if k.name != name {
			continue
		}
		seen = true
		for ip := range s.ips {
			set[net.JoinHostPort(ip, strconv.Itoa(s.port))] = true
		}
	}
	prev, wasReported := b.reported[name]
	if !seen || len(set) == 0 {
		if wasReported {
			delete(b.reported, name)
			b.lost(name)
		}
		return
	}
	addrs := make([]string, 0, len(set))
	for a := range set {
		addrs = append(addrs, a)
	}
	sort.Strings(addrs)
	key := strings.Join(addrs, ",")
	if wasReported && prev == key {
		return
	}
	b.reported[name] = key
	b.found(sdkp2p.DiscoveredPeer{PeerId: name, Addrs: addrs})
}

// dnssdProbe is the possibility probe. It checks, at the same time, each
// service type of the accounts open with p2p on (one process may serve
// several, each needing its own NSBonjourServices entry): a probe instance
// of the type, registered on the QUIC port, browsed for. Seen = possible;
// PolicyDenied (Local Network denied) or NoAuth (the type missing from
// NSBonjourServices) = restricted; not seen within dnssdProbeTimeout =
// restricted (the Local Network alert not answered yet), or nointerfaces
// without a usable IPv4 interface, either noted in driverError; unknown,
// with the error noted too, when the interfaces cannot be listed, the
// event queue cannot be allocated or an event was dropped. The verdict is
// possible only when every type says so (combineProbe), and then clears
// driverError unless an error was noted while it ran; a probe with an
// error overwrites it. Unknown without an error means only that the
// caller's context ended the probe: it leaves driverError as it was. The
// SDK runs it before every discovery session and, while it says anything but possible, again after its 5 s
// session retry delay, so an "Allow" in Settings after a "Don't Allow" is
// picked up within about 8 s (the delay plus one probe).
func dnssdProbe(ctx context.Context, port int) sdkp2p.Possibility {
	dnssdState.mu.Lock()
	gen := dnssdState.errGen
	dnssdState.mu.Unlock()
	types := currentProbeTypes()
	results := make([]probeResult, len(types))
	var wg sync.WaitGroup
	for i, typ := range types {
		wg.Go(func() { results[i] = probeTypeHook(ctx, port, typ) })
	}
	wg.Wait()
	p, err := combineProbe(results)
	dnssdState.mu.Lock()
	dnssdState.verdict = p.String()
	switch {
	case err != nil:
		setDriverErrorLocked(err)
	case p == sdkp2p.PossibilityPossible && dnssdState.errGen == gen:
		dnssdState.lastErr = "" // a clean probe: what failed before is past
	}
	dnssdState.mu.Unlock()
	return p
}

// probeResult is one service type's probe: its verdict and the dns_sd
// error behind it, if any.
type probeResult struct {
	p   sdkp2p.Possibility
	err error // a *dnssdError, or what else made the verdict
}

// combineProbe is the verdict over every type, and the error to report:
// an authorization error (NoAuth, PolicyDenied) on any type is restricted
// with that error (an app configuration error must be loud); then the
// first type, in order, whose verdict is restricted, nointerfaces or
// unknown, in that order of precedence, preferring within that verdict a
// type with an error (unknown without one is only a probe its context
// ended); possible only when all are.
func combineProbe(results []probeResult) (sdkp2p.Possibility, error) {
	for _, r := range results {
		var de *dnssdError
		if errors.As(r.err, &de) && (de.code == dnssdNoAuth || de.code == dnssdPolicyDenied) {
			return sdkp2p.PossibilityRestricted, r.err
		}
	}
	for _, want := range []sdkp2p.Possibility{sdkp2p.PossibilityRestricted, sdkp2p.PossibilityNoInterfaces, sdkp2p.PossibilityUnknown} {
		found := false
		for _, r := range results {
			if r.p != want {
				continue
			}
			if r.err != nil {
				return want, r.err
			}
			found = true
		}
		if found {
			return want, nil
		}
	}
	for _, r := range results {
		if r.p != sdkp2p.PossibilityPossible {
			return r.p, r.err
		}
	}
	return sdkp2p.PossibilityPossible, nil
}

// probeTypeHook is probeType; tests replace it.
var probeTypeHook = probeType

// evqHook is newEvq for the registration, the browse and the probe;
// tests replace it.
var evqHook = newEvq

// probeType probes one service type.
func probeType(ctx context.Context, port int, typ string) probeResult {
	if port <= 0 || port > 65535 {
		port = 9 // discard: nobody dials the probe instance
	}
	var rnd [6]byte
	_, _ = rand.Read(rnd[:])
	name := probeInstancePrefix + hex.EncodeToString(rnd[:])

	pctx, cancel := context.WithTimeout(ctx, dnssdProbeTimeout)
	defer cancel()
	q, err := evqHook(pctx)
	if err != nil {
		return probeResult{p: sdkp2p.PossibilityUnknown, err: fmt.Errorf("dns_sd probe %s: %w", typ, err)}
	}
	defer q.close()
	fail := func(code int32, op string) probeResult {
		return probeResult{p: possibilityFor(code), err: newDnssdError(code, op, typ)}
	}
	regId, code := q.start(evRegister, name, typ, dnssdDomain, "", port, 0)
	if code != 0 {
		return fail(code, "register")
	}
	browseId, code := q.start(evBrowse, "", typ, dnssdDomain, "", 0, 0)
	if code != 0 {
		return fail(code, "browse")
	}
	return readProbe(ctx, pctx, q, regId, browseId, name, typ)
}

// readProbe reads the probe's events until it sees its instance, an
// error, a dropped event (unknown: it may have been the instance) or
// pctx's end; ctx is the caller's.
func readProbe(ctx, pctx context.Context, q *evq, regId, browseId uint64, name, typ string) probeResult {
	fail := func(code int32, op string) probeResult {
		return probeResult{p: possibilityFor(code), err: newDnssdError(code, op, typ)}
	}
	for {
		ev, ok := q.next(pctx)
		if !ok {
			break
		}
		if err := q.dropError("probe", typ); err != nil {
			return probeResult{p: sdkp2p.PossibilityUnknown, err: err}
		}
		if ev.err != dnssdNoError {
			if ev.id == regId {
				return fail(ev.err, "register")
			}
			return fail(ev.err, "browse")
		}
		if ev.id == browseId && ev.name == name && ev.flags&dnssdFlagAdd != 0 {
			return probeResult{p: sdkp2p.PossibilityPossible}
		}
	}
	if ctx.Err() != nil {
		return probeResult{p: sdkp2p.PossibilityUnknown}
	}
	unseen := fmt.Errorf("dns_sd probe %s: probe instance not seen within %v", typ, dnssdProbeTimeout)
	usable, err := hasUsableIPv4()
	if err != nil {
		return probeResult{p: sdkp2p.PossibilityUnknown, err: fmt.Errorf("%w; listing the network interfaces failed: %v", unseen, err)}
	}
	if !usable {
		return probeResult{p: sdkp2p.PossibilityNoInterfaces, err: fmt.Errorf("%w; no usable IPv4 interface", unseen)}
	}
	return probeResult{p: sdkp2p.PossibilityRestricted, err: unseen}
}

// Tests replace them.
var (
	netInterfaces = net.Interfaces
	ifaceAddrs    = func(i net.Interface) ([]net.Addr, error) { return i.Addrs() }
)

// hasUsableIPv4: an up, multicast, non-loopback interface with an IPv4
// address (net.Interfaces works on Apple platforms); an error when the
// interfaces cannot be listed.
func hasUsableIPv4() (bool, error) {
	ifs, err := netInterfaces()
	if err != nil {
		return false, err
	}
	for _, i := range ifs {
		if i.Flags&net.FlagUp == 0 || i.Flags&net.FlagMulticast == 0 || i.Flags&net.FlagLoopback != 0 {
			continue
		}
		addrs, err := ifaceAddrs(i)
		if err != nil {
			continue
		}
		for _, a := range addrs {
			if n, ok := a.(*net.IPNet); ok && n.IP.To4() != nil {
				return true, nil
			}
		}
	}
	return false, nil
}
