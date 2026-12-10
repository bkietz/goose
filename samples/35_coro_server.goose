// A line server on coroutines (docs/design/coroutines.md 5): one frame per
// connection, in a slot_pool beside the connections', and an event loop that
// resumes the frames whose waits are over. The handler, `serve`, reads as
// blocking code -- read a line, answer it, send the answer -- and suspends
// inside `read_line` and `write_all` wherever the network is not ready. A
// frame here is a 4-byte link to its connection, a tag and a few integers;
// nothing in the loop allocates or calls through a pointer.
//
// The standard library has no sockets yet, so the network is the stand-in
// below: each client is a script whose bytes arrive a few a tick, and takes
// a few bytes of reply a tick. The handler and the loop are written as they
// would be over real nonblocking sockets and a readiness poll.
import std;
import slot_pool;

// ---- The stand-in network --------------------------------------------------

struct Peer {
    script:   const u8[:], // What the client sends, start to end.
    opens:    i64,         // The tick it connects at.
    rate:     i64,         // Bytes of it that arrive each tick.
    window:   i64,         // Bytes of reply it takes each tick.
    hangs_up: bool,        // Whether it closes once its script is sent.
    arrived:  i64,
    read:     i64,
    room:     i64,
    reply:    u8[..256],
}

var peers: Peer[>..] = [];

const AGAIN = -1;

// Appends what has arrived and is unread to buf: the count, or AGAIN.
fn recv(fd: i64, buf: u8[..128]&) -> i64 {
    let p .= peers[fd];
    guard p.arrived > p.read else { return AGAIN; }
    let got = p.script[p.read..p.arrived];
    buf.append(got);
    p.read = p.arrived;
    got.len
}

// Sends as much of out as the client takes now: the count, or AGAIN.
fn send(fd: i64, out: const u8[:]) -> i64 {
    let p .= peers[fd];
    guard p.room > 0 else { return AGAIN; }
    let n = if out.len < p.room { out.len } else { p.room };
    p.reply.append(out[..n]);
    p.room -= n;
    n
}

// ---- The coroutine --------------------------

struct Conn { fd: i64, inbuf: u8[..128], outbuf: u8[..128], total: i64 }
var conns = slot_pool<Conn> { .. };
type ConnRef = Conn&<u32 in conns.items>;

var grand_total: i64 = 0;
const IDLE = 6;
var now = 0;

var frames = slot_pool<serve> { .. };
type FrameRef = serve&<u32 in frames.items>;

// A task: its frame's slot in the pool, and what it waits for since when.
enum Status { AwaitingReadable, AwaitingWritable, Ready, Hangup, Timeout }
struct Task { conn: ConnRef?, frame: FrameRef?, status: Status, suspended_at: i64 }
var tasks: Task[>..] = [];

coro fn readable(fd: i64) -> bool {
    let t .= tasks[fd];
    t.status = Status.AwaitingReadable;
    t.suspended_at = now;

    yield;

    match t.status { Hangup, Timeout => false, Ready => true, _ => { abort("inapplicable"); } }
}

coro fn writable(fd: i64) -> bool {
    let t .= tasks[fd];
    t.status = Status.AwaitingWritable;
    t.suspended_at = now;

    yield;

    match t.status { Hangup => false, Ready => true, _ => { abort("inapplicable"); } }
}

// Waits until inbuf holds a whole line; false when the client is gone or
// has been silent too long. The yield lists the answers this wait takes: a
// loop that passed another would abort here, not be read as a hangup.
coro fn read_line(c: ConnRef) -> bool {
    loop {
        if find(c.inbuf[..], "\n") >= 0 { return true; }
        if recv(c.fd, c.inbuf) != AGAIN { continue; }
        if !c.fd.readable() { return false; }
    }
}

// Sends all of outbuf, however many pieces the client takes it in.
coro fn write_all(c: ConnRef) -> bool {
    var done = 0;
    while done < c.outbuf.len {
        let n = send(c.fd, c.outbuf[done..]);
        if n != AGAIN {
            done += n;
            continue;
        }
        if !c.fd.writable() { return false; }
    }
    c.outbuf.clear();
    true
}

// The protocol itself is an ordinary function over the buffers: it answers
// the first line of inbuf into outbuf and says whether that ends the session.
fn respond(c: ConnRef) -> bool {
    let end = find(c.inbuf[..], "\n");
    let line = c.inbuf[..end];
    var quit = false;
    if starts_with(line, "add ") {
        let n, ok = parse_int(line[4..]);
        if ok {
            c.total += n;
            grand_total += n;
            format(c.outbuf, "= ", c.total, "\n");
        } else {
            c.outbuf.append("? not a number\n");
        }
    } else if line == "bye" {
        format(c.outbuf, "bye, ", c.total, " of ", grand_total, "\n");
        quit = true;
    } else {
        c.outbuf.append("? add N, or bye\n");
    }
    // What follows the line stays for the next request.
    let rest = c.inbuf.len - end - 1;
    for i in rest { c.inbuf[i] = c.inbuf[end + 1 + i]; }
    c.inbuf.resize(rest);
    quit
}

// One connection, from its first byte to its last: the requests served.
coro fn serve(c: ConnRef) -> i64 {
    var served = 0;
    while read_line(c) {
        let quit = respond(c);
        guard write_all(c) else { break; }
        served += 1;
        if quit { break; }
    }
    served
}

fn main() {
    peers.push(Peer { script: "add 5\nadd 7\nbye\n", opens: 0, rate: 4, window: 64, hangs_up: false,
                      arrived: 0, read: 0, room: 0, reply: [] });
    peers.push(Peer { script: "add 100\nadd x\nadd 1\nbye\n", opens: 1, rate: 9, window: 3,
                      hangs_up: false, arrived: 0, read: 0, room: 0, reply: [] });
    peers.push(Peer { script: "add 3\nadd 4\n", opens: 3, rate: 5, window: 64, hangs_up: true,
                      arrived: 0, read: 0, room: 0, reply: [] });
    peers.push(Peer { script: "add 1\nad", opens: 4, rate: 2, window: 64, hangs_up: false,
                      arrived: 0, read: 0, room: 0, reply: [] });

    var open = 0;
    var most = 0;
    var resumes = 0;
    var requests = 0;
    var finished = 0;
    while finished < peers.len {
        // The network moves on.
        for &p in peers {
            guard now >= p.opens;
            p.arrived = min(p.arrived + p.rate, p.script.len);
            p.room = p.window;
        }
        // New connections: a Conn and a frame each, in slots the pools reuse.
        for &p, fd in peers {
            guard p.opens == now;
            let conn .= conns.alloc_ref(Conn { fd: fd, inbuf: [], outbuf: [], total: 0 });
            let frame .= frames.alloc_ref(serve { conn });
            while fd >= tasks.len { tasks.push(default<Task>()); }
            // A new frame is resumed once to start it; what that passes is not seen.
            tasks[fd] = Task { conn, frame, Status.AwaitingReadable, now - IDLE };
            open += 1;
            if open > most { most = open; }
            print("tick ", now, ": client ", fd, " connects, task ", frames.items.index_of(frame));
        }
        // Every task whose wait is over runs to its next one.
        for &t, fd in tasks {
            let conn .= t.conn;
            let frame .= t.frame;
            guard conn && frame;

            let peer .= peers[conn.fd];
            if t.status == Status.AwaitingWritable {
                if peer.room > 0 { t.status = Status.Ready; }
            } else {
                if peer.arrived > peer.read { t.status = Status.Ready; }
                else if peer.hangs_up && peer.read == peer.script.len { t.status = Status.Hangup; }
                else if now - t.suspended_at >= IDLE { t.status = Status.Timeout; }
            }
            match t.status { AwaitingReadable, AwaitingWritable => { continue; }, _ => {} };

            resumes += 1;
            let _, more = resume(frame);
            guard !more;
            let served = result(frame);

            print("tick ", now, ": client ", fd, " done, ", served, " served",
                match t.status { Hangup => ", hung up", Timeout => ", timed out", _ => "" });
            requests += served;
            finished += 1;
            open -= 1;
            t.conn .= null;
            t.frame .= null;
            conns.free_ref(conn);
            frames.free_ref(frame);
        }
        now += 1;
    }
    for &p, fd in peers {
        for line in split(p.reply[..], '\n') {
            if line.len > 0 { print("client ", fd, " got: ", line); }
        }
    }
    print(requests, " requests on ", peers.len, " connections in ", now, " ticks and ", resumes,
          " resumes, at most ", most, " at once in ", frames.items.len, " frames");
}
