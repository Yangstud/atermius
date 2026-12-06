package remoteaccess

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"sync"
	"time"
)

// The target side of the channel multiplexer (protocol §13), matching
// apps/client/lib/remote_access/core/channel_mux.dart: requester-opened odd
// channels, per-direction credit windows, WINDOW once a quarter window was
// consumed, CTRL `eof` half-close and CLOSE echo.

const (
	chanPending = iota
	chanOpen
)

var errChannelClosed = errors.New("channel closed")

// openDecision is what an OPEN handler returns.
type openDecision struct {
	info   map[string]any
	window int64
	run    func(*muxChannel)
	cancel func()
}

type openHandler func(ch *muxChannel, params map[string]any) (*openDecision, *Error)

type targetMux struct {
	link     *linkSocket
	onOpen   openHandler
	onChange func()
	// requester mode: this side opens odd channels and waits for
	// ACCEPT or REJECT; an OPEN from the peer is a protocol error.
	requester bool
	nextID    uint32

	mu          sync.Mutex
	channels    map[uint32]*muxChannel
	usedIDs     map[uint32]bool
	rejectedIDs map[uint32]bool
	closed      bool
}

func newTargetMux(link *linkSocket, onOpen openHandler) *targetMux {
	return &targetMux{
		link: link, onOpen: onOpen,
		channels: map[uint32]*muxChannel{}, usedIDs: map[uint32]bool{}, rejectedIDs: map[uint32]bool{},
	}
}

type muxChannel struct {
	mux  *targetMux
	id   uint32
	kind string

	// sendMu orders this channel's outgoing frames against its CLOSE.
	sendMu      sync.Mutex
	localClosed bool

	mu               sync.Mutex
	cond             *sync.Cond
	state            int
	sendCredit       int64
	receiveWindow    int64
	receiveAllowance int64
	consumed         int64
	remoteClosed     bool
	fullyClosed      bool
	peerEOF          bool
	inbox            [][]byte
	closeCode        string
	accepted         map[string]any
	done             chan struct{}
}

func validWindow(value any) (int64, bool) {
	return intField(value, minWindow, maxWindow)
}

// active counts channels that are open or pending.
func (m *targetMux) active() int {
	n := 0
	for _, ch := range m.channels {
		if !ch.fullyClosed {
			n++
		}
	}
	return n
}

// count is the number of live channels (for status and the device limit).
func (m *targetMux) count() int {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.active()
}

func (m *targetMux) kinds() []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	var kinds []string
	for _, ch := range m.channels {
		if !ch.fullyClosed {
			kinds = append(kinds, ch.kind)
		}
	}
	return kinds
}

func jsonCode(code string) []byte {
	body, _ := json.Marshal(map[string]string{"code": code})
	return body
}

// handle processes one decrypted channel frame from the frame loop. A
// returned error is fatal for the link (PROTOCOL_ERROR).
func (m *targetMux) handle(frame inFrame) error {
	if frame.channel == 0 {
		return errProtocol
	}
	switch frame.typ {
	case frameOpen:
		if m.requester {
			return errProtocol
		}
		return m.handleOpen(frame.channel, frame.body)
	case frameAccept, frameReject:
		if !m.requester {
			return errProtocol
		}
		return m.handleAnswer(frame)
	case frameData, frameWindow, frameCtrl:
		ch, err := m.channelFor(frame.channel, false)
		if err != nil {
			return err
		}
		switch frame.typ {
		case frameData:
			ch.onData(frame.body)
		case frameWindow:
			ch.onWindow(frame.body)
		default:
			ch.onCtrl(frame.body)
		}
		return nil
	case frameClose:
		m.mu.Lock()
		_, live := m.channels[frame.channel]
		if !live && m.rejectedIDs[frame.channel] {
			delete(m.rejectedIDs, frame.channel)
			m.mu.Unlock()
			return nil
		}
		m.mu.Unlock()
		ch, err := m.channelFor(frame.channel, true)
		if err != nil {
			return err
		}
		ch.onClose(frame.body)
		return nil
	}
	// ACCEPT/REJECT from a requester, or an unexpected type.
	return errProtocol
}

func (m *targetMux) channelFor(id uint32, allowPending bool) (*muxChannel, error) {
	m.mu.Lock()
	ch := m.channels[id]
	m.mu.Unlock()
	if ch == nil {
		return nil, errProtocol
	}
	ch.mu.Lock()
	defer ch.mu.Unlock()
	if ch.fullyClosed || ch.remoteClosed || (!allowPending && ch.state == chanPending) {
		return nil, errProtocol
	}
	return ch, nil
}

func (m *targetMux) handleOpen(id uint32, body []byte) error {
	m.mu.Lock()
	if m.closed {
		m.mu.Unlock()
		return nil
	}
	if id%2 == 0 || m.usedIDs[id] || m.active() >= maxChannels {
		m.mu.Unlock()
		return errProtocol
	}
	m.usedIDs[id] = true
	params, err := decodeJSONObject(body)
	if err != nil {
		m.rejectedIDs[id] = true
		m.mu.Unlock()
		_ = m.link.writeFrame(frameReject, id, jsonCode(CodeProtocolError))
		return nil
	}
	kind, _ := params["kind"].(string)
	if len(kind) > 64 {
		kind = ""
	}
	ch := &muxChannel{mux: m, id: id, kind: kind, state: chanPending, receiveWindow: minWindow,
		receiveAllowance: minWindow, done: make(chan struct{})}
	ch.cond = sync.NewCond(&ch.mu)
	m.channels[id] = ch
	m.mu.Unlock()
	window, ok := validWindow(params["window"])
	if kind == "" || !ok {
		ch.reject(CodeProtocolError)
		return nil
	}
	ch.mu.Lock()
	ch.sendCredit = window
	ch.mu.Unlock()
	m.changed()
	go m.decide(ch, params)
	return nil
}

func (m *targetMux) changed() {
	if m.onChange != nil {
		m.onChange()
	}
}

func (m *targetMux) decide(ch *muxChannel, params map[string]any) {
	decision, rejection := m.onOpen(ch, params)
	if rejection != nil {
		ch.reject(rejection.Code)
		return
	}
	if _, ok := validWindow(decision.window); !ok {
		if decision.cancel != nil {
			decision.cancel()
		}
		ch.reject(CodeInternal)
		return
	}
	ch.mu.Lock()
	gone := ch.fullyClosed
	m.mu.Lock()
	linkClosed := m.closed
	m.mu.Unlock()
	if gone || linkClosed {
		ch.mu.Unlock()
		if decision.cancel != nil {
			decision.cancel()
		}
		return
	}
	ch.receiveWindow = decision.window
	ch.receiveAllowance = decision.window
	ch.state = chanOpen
	remoteClosed := ch.remoteClosed
	ch.mu.Unlock()
	info := map[string]any{}
	for k, v := range decision.info {
		info[k] = v
	}
	info["window"] = decision.window
	accept, _ := json.Marshal(info)
	if err := ch.send(frameAccept, accept); err != nil {
		if decision.cancel != nil {
			decision.cancel()
		}
		ch.terminate(CodeLinkClosed)
		return
	}
	if remoteClosed {
		// The requester closed while we decided: finish the close.
		if decision.cancel != nil {
			decision.cancel()
		}
		ch.finishRemoteClose()
		return
	}
	m.changed()
	go func() {
		decision.run(ch)
		ch.close(closeNormal)
	}()
}

// closeNormal is the normal channel close code.
const closeNormal = "closed"

// closeAll ends every channel without frames (the link is gone).
func (m *targetMux) closeAll(code string) {
	m.mu.Lock()
	if m.closed {
		m.mu.Unlock()
		return
	}
	m.closed = true
	channels := make([]*muxChannel, 0, len(m.channels))
	for _, ch := range m.channels {
		channels = append(channels, ch)
	}
	m.mu.Unlock()
	for _, ch := range channels {
		ch.terminate(code)
	}
	m.changed()
}

func (m *targetMux) forget(ch *muxChannel) {
	m.mu.Lock()
	if m.channels[ch.id] == ch {
		delete(m.channels, ch.id)
	}
	m.mu.Unlock()
	m.changed()
}

// send writes one frame of this channel unless it was closed locally.
func (ch *muxChannel) send(typ byte, body []byte) error {
	ch.sendMu.Lock()
	defer ch.sendMu.Unlock()
	if ch.localClosed {
		return errChannelClosed
	}
	return ch.mux.link.writeFrame(typ, ch.id, body)
}

// sendClose sends CLOSE once; it reports whether this call sent it.
func (ch *muxChannel) sendClose(typ byte, code string) bool {
	ch.sendMu.Lock()
	defer ch.sendMu.Unlock()
	if ch.localClosed {
		return false
	}
	ch.localClosed = true
	_ = ch.mux.link.writeFrame(typ, ch.id, jsonCode(code))
	return true
}

func (ch *muxChannel) isLocalClosed() bool {
	ch.sendMu.Lock()
	defer ch.sendMu.Unlock()
	return ch.localClosed
}

func (ch *muxChannel) reject(code string) {
	ch.mu.Lock()
	remote := ch.remoteClosed
	if ch.closeCode == "" {
		ch.closeCode = code
	}
	ch.remoteClosed = true
	ch.mu.Unlock()
	if !remote {
		ch.mux.mu.Lock()
		ch.mux.rejectedIDs[ch.id] = true
		ch.mux.mu.Unlock()
	}
	ch.sendClose(frameReject, code)
	ch.finish(code)
}

func (ch *muxChannel) onData(body []byte) {
	ch.mu.Lock()
	if len(body) == 0 || len(body) > maxPayload || int64(len(body)) > ch.receiveAllowance {
		ch.mu.Unlock()
		ch.reset(CodeProtocolError)
		return
	}
	ch.receiveAllowance -= int64(len(body))
	ch.mu.Unlock()
	if ch.isLocalClosed() {
		return
	}
	ch.mu.Lock()
	ch.inbox = append(ch.inbox, append([]byte(nil), body...))
	ch.cond.Broadcast()
	ch.mu.Unlock()
}

func (ch *muxChannel) onWindow(body []byte) {
	if len(body) != 4 {
		ch.reset(CodeProtocolError)
		return
	}
	increment := int64(binary.BigEndian.Uint32(body))
	ch.mu.Lock()
	if increment < 1 || increment > 0x7fffffff || ch.sendCredit+increment > 0xffffffff {
		ch.mu.Unlock()
		ch.reset(CodeProtocolError)
		return
	}
	ch.sendCredit += increment
	ch.cond.Broadcast()
	ch.mu.Unlock()
}

func (ch *muxChannel) onCtrl(body []byte) {
	message, err := decodeJSONObject(body)
	if err != nil {
		ch.reset(CodeProtocolError)
		return
	}
	t, ok := message["t"].(string)
	if !ok {
		ch.reset(CodeProtocolError)
		return
	}
	if t == "eof" {
		ch.mu.Lock()
		ch.peerEOF = true
		ch.cond.Broadcast()
		ch.mu.Unlock()
	}
	// Other channel CTRL messages are not used by egress.tcp.
}

func (ch *muxChannel) onClose(body []byte) {
	code := "closed"
	if payload, err := decodeJSONObject(body); err == nil {
		if c, ok := payload["code"].(string); ok && len(c) <= 64 {
			code = c
		}
	}
	ch.mu.Lock()
	ch.remoteClosed = true
	if ch.closeCode == "" {
		ch.closeCode = code
	}
	pending := ch.state == chanPending
	ch.cond.Broadcast()
	ch.mu.Unlock()
	if pending && ch.mux.requester {
		ch.finish(code)
		return
	}
	if pending {
		// The decision is still running; it finishes the close.
		return
	}
	ch.finishRemoteClose()
}

func (ch *muxChannel) finishRemoteClose() {
	ch.mu.Lock()
	code := ch.closeCode
	if code == "" {
		code = "closed"
	}
	ch.mu.Unlock()
	ch.sendClose(frameClose, code)
	ch.finish(code)
}

// reset closes this channel after a peer violation.
func (ch *muxChannel) reset(code string) {
	ch.mu.Lock()
	if ch.fullyClosed {
		ch.mu.Unlock()
		return
	}
	ch.closeCode = code
	ch.inbox = nil
	remote := ch.remoteClosed
	ch.cond.Broadcast()
	ch.mu.Unlock()
	ch.sendClose(frameClose, code)
	ch.signalDone()
	if remote {
		ch.finish(code)
	}
}

// close is the local close (normal end or handler error).
func (ch *muxChannel) close(code string) {
	ch.mu.Lock()
	if ch.closeCode == "" {
		ch.closeCode = code
	}
	ch.inbox = nil
	remote := ch.remoteClosed
	ch.cond.Broadcast()
	ch.mu.Unlock()
	ch.sendClose(frameClose, code)
	ch.signalDone()
	if remote {
		ch.finish(code)
	}
}

func (ch *muxChannel) signalDone() {
	ch.mu.Lock()
	defer ch.mu.Unlock()
	select {
	case <-ch.done:
	default:
		close(ch.done)
	}
}

func (ch *muxChannel) finish(code string) {
	ch.mu.Lock()
	if ch.fullyClosed {
		ch.mu.Unlock()
		return
	}
	ch.fullyClosed = true
	ch.cond.Broadcast()
	ch.mu.Unlock()
	ch.signalDone()
	ch.mux.forget(ch)
}

// terminate ends the channel with the link: no frames.
func (ch *muxChannel) terminate(code string) {
	ch.sendMu.Lock()
	ch.localClosed = true
	ch.sendMu.Unlock()
	ch.mu.Lock()
	if ch.closeCode == "" {
		ch.closeCode = code
	}
	ch.remoteClosed = true
	ch.fullyClosed = true
	ch.inbox = nil
	ch.cond.Broadcast()
	ch.mu.Unlock()
	ch.signalDone()
}

// closedNow reports whether the channel can no longer carry data.
func (ch *muxChannel) closedLocked() bool {
	select {
	case <-ch.done:
		return true
	default:
	}
	return ch.remoteClosed || ch.fullyClosed
}

// write sends DATA within the send credit, waiting for WINDOW.
func (ch *muxChannel) write(data []byte) error {
	for len(data) > 0 {
		ch.mu.Lock()
		for ch.sendCredit <= 0 && !ch.closedLocked() {
			ch.cond.Wait()
		}
		if ch.closedLocked() {
			ch.mu.Unlock()
			return errChannelClosed
		}
		n := min(int64(len(data)), int64(maxPayload), ch.sendCredit)
		ch.sendCredit -= n
		ch.mu.Unlock()
		if err := ch.send(frameData, data[:n]); err != nil {
			return err
		}
		data = data[n:]
	}
	return nil
}

func (ch *muxChannel) sendEOF() error {
	return ch.send(frameCtrl, []byte(`{"t":"eof"}`))
}

// read returns the next received chunk, or (nil, true) once the peer sent
// CTRL eof and every earlier chunk was read, or an error when the channel
// closed without EOF.
func (ch *muxChannel) read() ([]byte, bool, error) {
	ch.mu.Lock()
	defer ch.mu.Unlock()
	for len(ch.inbox) == 0 && !ch.peerEOF && !ch.closedLocked() {
		ch.cond.Wait()
	}
	// Data received before the peer's CLOSE is still delivered; a local
	// close or reset empties the inbox.
	if len(ch.inbox) > 0 {
		chunk := ch.inbox[0]
		ch.inbox[0] = nil
		ch.inbox = ch.inbox[1:]
		return chunk, false, nil
	}
	if ch.peerEOF {
		return nil, true, nil
	}
	return nil, false, errChannelClosed
}

// consumed returns credit for n bytes written to the sink, batched per
// quarter window.
func (ch *muxChannel) consumedBytes(n int) {
	ch.mu.Lock()
	ch.consumed += int64(n)
	if ch.consumed < max(1, ch.receiveWindow/4) || ch.closedLocked() {
		ch.mu.Unlock()
		return
	}
	increment := ch.consumed
	ch.consumed = 0
	ch.receiveAllowance += increment
	ch.mu.Unlock()
	var body [4]byte
	binary.BigEndian.PutUint32(body[:], uint32(increment))
	_ = ch.send(frameWindow, body[:])
}

// newRequesterMux is the requester side of a secured link.
func newRequesterMux(link *linkSocket) *targetMux {
	m := newTargetMux(link, nil)
	m.requester = true
	m.nextID = 1
	return m
}

// handleAnswer applies ACCEPT or REJECT to a channel this side opened.
func (m *targetMux) handleAnswer(frame inFrame) error {
	m.mu.Lock()
	ch := m.channels[frame.channel]
	m.mu.Unlock()
	if ch == nil {
		return errProtocol
	}
	body, err := decodeJSONObject(frame.body)
	if err != nil {
		return errProtocol
	}
	ch.mu.Lock()
	if ch.state != chanPending || ch.fullyClosed {
		ch.mu.Unlock()
		return errProtocol
	}
	if frame.typ == frameReject {
		code, _ := body["code"].(string)
		if !codePattern.MatchString(code) {
			code = CodeProtocolError
		}
		ch.closeCode = code
		ch.remoteClosed = true
		ch.mu.Unlock()
		// A rejected channel is over on both sides: no CLOSE follows.
		ch.sendMu.Lock()
		ch.localClosed = true
		ch.sendMu.Unlock()
		ch.finish(code)
		return nil
	}
	window, ok := validWindow(body["window"])
	if !ok {
		ch.mu.Unlock()
		return errProtocol
	}
	ch.sendCredit = window
	ch.state = chanOpen
	ch.accepted = body
	ch.cond.Broadcast()
	ch.mu.Unlock()
	m.changed()
	return nil
}

// open sends OPEN for a new requester channel and waits for the answer.
func (m *targetMux) open(ctx context.Context, params map[string]any, window int64, deadline time.Time) (*muxChannel, map[string]any, error) {
	m.mu.Lock()
	if m.closed {
		m.mu.Unlock()
		return nil, nil, &Error{Code: CodeLinkClosed}
	}
	if m.active() >= maxChannels {
		m.mu.Unlock()
		return nil, nil, &Error{Code: CodeChannelLimit}
	}
	id := m.nextID
	m.nextID += 2
	ch := &muxChannel{mux: m, id: id, state: chanPending, receiveWindow: window, receiveAllowance: window,
		done: make(chan struct{})}
	ch.kind, _ = params["kind"].(string)
	ch.cond = sync.NewCond(&ch.mu)
	m.channels[id] = ch
	m.usedIDs[id] = true
	m.mu.Unlock()
	body := map[string]any{}
	for k, v := range params {
		body[k] = v
	}
	body["window"] = window
	encoded, err := json.Marshal(body)
	if err != nil {
		return nil, nil, err
	}
	if err := ch.send(frameOpen, encoded); err != nil {
		ch.terminate(CodeLinkClosed)
		m.forget(ch)
		return nil, nil, &Error{Code: CodeLinkClosed}
	}
	wake := func() {
		ch.mu.Lock()
		ch.cond.Broadcast()
		ch.mu.Unlock()
	}
	timer := time.AfterFunc(time.Until(deadline), wake)
	defer timer.Stop()
	stop := context.AfterFunc(ctx, wake)
	defer stop()
	ch.mu.Lock()
	for ch.state == chanPending && !ch.fullyClosed && !ch.remoteClosed && time.Now().Before(deadline) && ctx.Err() == nil {
		ch.cond.Wait()
	}
	state, code, accepted := ch.state, ch.closeCode, ch.accepted
	ch.mu.Unlock()
	if state == chanOpen && accepted != nil {
		return ch, accepted, nil
	}
	if code == "" {
		if ctx.Err() != nil {
			ch.close(closeNormal)
			return nil, nil, ctx.Err()
		}
		code = CodeTargetTimeout
		ch.close(CodeTargetTimeout)
	}
	return nil, nil, &Error{Code: code}
}
