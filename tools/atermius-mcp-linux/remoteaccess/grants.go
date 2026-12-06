package remoteaccess

import (
	"sort"
	"sync"
	"time"
)

// Grants of this target instance (design §7.12), in memory only: 8 h
// absolute, 30 min idle with no link (Web: 60 s), at most 32.
const (
	grantTTL      = 8 * time.Hour
	grantIdleTTL  = 30 * time.Minute
	webGrantIdle  = 60 * time.Second
	maxGrants     = 32
	tierStrong    = "strong"
	tierLimited   = "limited"
	grantTTLSecs  = int64(grantTTL / time.Second)
	idleTTLSecs   = int64(grantIdleTTL / time.Second)
	webIdleTTLSec = int64(webGrantIdle / time.Second)
)

type grant struct {
	id              string
	requester       string
	tier            string
	pinVerified     bool
	resumable       bool
	revocationEpoch int64
	pinGeneration   int64
	secret          []byte
	issuedAt        time.Time
	expiresAt       time.Time
	idle            time.Duration
	lastUsed        time.Time
	openLinks       int
}

type grantBook struct {
	mu     sync.Mutex
	now    func() time.Time
	grants map[string]*grant
}

func newGrantBook(now func() time.Time) *grantBook {
	return &grantBook{now: now, grants: map[string]*grant{}}
}

func (g *grant) deadline() time.Time {
	if g.openLinks == 0 {
		if idle := g.lastUsed.Add(g.idle); idle.Before(g.expiresAt) {
			return idle
		}
	}
	return g.expiresAt
}

func (b *grantBook) live(g *grant) bool { return g.deadline().After(b.now()) }

func (b *grantBook) isValid(id, requester string) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	g := b.grants[id]
	return g != nil && b.live(g) && g.requester == requester
}

func (b *grantBook) touch(id string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if g := b.grants[id]; g != nil && b.live(g) {
		g.lastUsed = b.now()
	}
}

func (b *grantBook) linkOpened(id string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if g := b.grants[id]; g != nil && b.live(g) {
		g.openLinks++
		g.lastUsed = b.now()
	}
}

func (b *grantBook) linkClosed(id string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if g := b.grants[id]; g != nil {
		if g.openLinks > 0 {
			g.openLinks--
		}
		g.lastUsed = b.now()
	}
}

func (b *grantBook) removeLocked(id string) bool {
	g := b.grants[id]
	if g == nil {
		return false
	}
	delete(b.grants, id)
	wipe(g.secret)
	return true
}

// revokeWhere removes the matching grants and returns their ids.
func (b *grantBook) revokeWhere(match func(*grant) bool) []string {
	b.mu.Lock()
	var ids []string
	for id, g := range b.grants {
		if match(g) {
			ids = append(ids, id)
		}
	}
	for _, id := range ids {
		b.removeLocked(id)
	}
	b.mu.Unlock()
	return ids
}

func (b *grantBook) expire() []string {
	now := b.now()
	return b.revokeWhere(func(g *grant) bool { return !g.deadline().After(now) })
}

func (b *grantBook) issue(requester, tier string, pinVerified, resumable bool, epoch, generation int64, secret []byte) *grant {
	b.expire()
	b.mu.Lock()
	defer b.mu.Unlock()
	for len(b.grants) >= maxGrants {
		var pool []*grant
		for _, g := range b.grants {
			if g.openLinks == 0 {
				pool = append(pool, g)
			}
		}
		if len(pool) == 0 {
			for _, g := range b.grants {
				pool = append(pool, g)
			}
		}
		sort.Slice(pool, func(i, j int) bool { return pool[i].lastUsed.Before(pool[j].lastUsed) })
		b.removeLocked(pool[0].id)
	}
	now := b.now()
	id := B64u(randomBytes(16))
	for b.grants[id] != nil {
		id = B64u(randomBytes(16))
	}
	idle := grantIdleTTL
	if !resumable {
		idle = webGrantIdle
	}
	g := &grant{
		id: id, requester: requester, tier: tier, pinVerified: pinVerified, resumable: resumable,
		revocationEpoch: epoch, pinGeneration: generation, secret: append([]byte(nil), secret...),
		issuedAt: now, expiresAt: now.Add(grantTTL), idle: idle, lastUsed: now,
	}
	b.grants[id] = g
	return g
}

// resume returns a copy of the grant's secret and the grant, or nil.
func (b *grantBook) resume(id, requester string, epoch, generation int64) ([]byte, *grant) {
	b.expire()
	b.mu.Lock()
	defer b.mu.Unlock()
	g := b.grants[id]
	if g == nil || !g.resumable || g.requester != requester {
		return nil, nil
	}
	if g.revocationEpoch != epoch || g.pinGeneration != generation {
		b.removeLocked(id)
		return nil, nil
	}
	g.lastUsed = b.now()
	copyOf := *g
	return append([]byte(nil), g.secret...), &copyOf
}
