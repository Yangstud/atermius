package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"sync"
	"time"

	"github.com/aterm-project/atermius/tools/atermius-mcp-linux/sshcore"
)

type activeSession struct {
	ssh      *sshcore.Session
	settings settings
	lastUse  time.Time
}
type sessionPool struct {
	mu      sync.Mutex
	items   map[string]*activeSession
	opening int
	closed  bool
	ctx     context.Context
	cancel  context.CancelFunc
	wg      sync.WaitGroup
}

func newSessionPool() *sessionPool {
	ctx, cancel := context.WithCancel(context.Background())
	p := &sessionPool{items: map[string]*activeSession{}, ctx: ctx, cancel: cancel}
	p.wg.Add(1)
	go func() {
		defer p.wg.Done()
		tick := time.NewTicker(time.Minute)
		defer tick.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-tick.C:
				p.reap()
			}
		}
	}()
	return p
}

func (p *sessionPool) reap() {
	p.mu.Lock()
	var stale []*sshcore.Session
	for id, s := range p.items {
		ended := false
		select {
		case <-s.ssh.Done():
			ended = true
		default:
		}
		if ended || time.Since(s.lastUse) >= 10*time.Minute {
			delete(p.items, id)
			stale = append(stale, s.ssh)
		}
	}
	p.mu.Unlock()
	for _, s := range stale {
		s.Close()
	}
}

func (p *sessionPool) login(ctx context.Context, s settings, password string) (string, error) {
	p.mu.Lock()
	if p.closed || len(p.items)+p.opening >= 32 {
		p.mu.Unlock()
		return "", errors.New("SSH session capacity unavailable")
	}
	p.opening++
	p.wg.Add(1)
	p.mu.Unlock()
	defer func() { p.mu.Lock(); p.opening--; p.mu.Unlock(); p.wg.Done() }()
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	stop := context.AfterFunc(p.ctx, cancel)
	defer stop()
	idBytes := make([]byte, 24)
	if _, err := rand.Read(idBytes); err != nil {
		return "", err
	}
	id := hex.EncodeToString(idBytes)
	conn, err := sshcore.OpenSession(ctx, s.target, password)
	if err != nil {
		return "", err
	}
	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		conn.Close()
		return "", errors.New("server is stopping")
	}
	s.target = conn.Target
	p.items[id] = &activeSession{conn, s, time.Now()}
	p.mu.Unlock()
	return id, nil
}

func (p *sessionPool) get(id string) (settings, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if s := p.items[id]; s != nil {
		select {
		case <-s.ssh.Done():
			delete(p.items, id)
		default:
			s.lastUse = time.Now()
			return s.settings, nil
		}
	}
	return settings{}, errors.New("SSH session is closed or unknown; use ssh_login")
}

func (p *sessionPool) logout(id string) error {
	p.mu.Lock()
	s := p.items[id]
	delete(p.items, id)
	p.mu.Unlock()
	if s == nil {
		return errors.New("SSH session is closed or unknown")
	}
	s.ssh.Close()
	return nil
}

func (p *sessionPool) close() {
	p.mu.Lock()
	p.closed = true
	p.cancel()
	items := p.items
	p.items = map[string]*activeSession{}
	p.mu.Unlock()
	for _, s := range items {
		s.ssh.Close()
	}
	p.wg.Wait()
}
