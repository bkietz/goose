// Entity scripts as coroutines: each guard of a small map runs a `coro fn`
// written as the straight-line story of what it does -- walk the route, look
// around at each stop, chase the intruder when one shows, give up and go
// back -- and the game loop resumes every script once a tick.
//
// A script never moves its guard. It yields what it wants to do (an Act)
// and is resumed with what the guard senses next tick (a Sense); the world
// applies the acts. The protocol between scripts and the loop is those two
// types, and the loop is an ordinary function over an array of frames.
//
// A frame is a value: the loop keeps a copy of every script beside a copy
// of the world, and replays from that checkpoint with another intruder.
import std;

const WIDTH = 16;
const HEIGHT = 5;

fn sign(v: i64) -> i64 { if v > 0 { 1 } else if v < 0 { -1 } else { 0 } }

struct Point { x: i64, y: i64 }

struct Guard { name: u8, at: Point, alerts: i64 }

struct Sense { seen: bool, target: Point }
fn sense(g: Guard&, intruder: Point) -> Sense {
    let seen = abs(intruder.x - g.at.x) <= 2 && abs(intruder.y - g.at.y) <= 1;
    Sense { seen, intruder }
}

coro fn step_toward(g: Guard&, x: i64, y: i64) -> Sense {
    let dx = sign(x - g.at.x);
    let dy = if dx == 0 { sign(y - g.at.y) } else { 0 };
    g.at.x += dx;
    g.at.y += dy;
    yield;
    return g.sense(world.intruder);
}

coro fn idle(g: Guard&) -> Sense {
    yield;
    return g.sense(world.intruder);
}

coro fn shout(g: Guard&) -> Sense {
    print("tick ", world.tick, ": ", [g.name][..], " shouts");
    yield;
    return g.sense(world.intruder);
}

// One step a tick toward (x, y), along x first; false if the intruder came
// into view on the way.
coro fn walk_to(g: Guard&, x: i64, y: i64) -> bool {
    while g.at.x != x || g.at.y != y {
        if g.step_toward(x, y).seen { return false; }
    }
    true
}

// Stands for n ticks; false if the intruder came into view.
coro fn look_around(g: Guard&, n: i64) -> bool {
    for i in n {
        if g.idle().seen { return false; }
    }
    true
}

// Shouts once, then follows the intruder until it is out of view for
// `patience` ticks in a row.
coro fn chase(g: Guard&, patience: i64) {
    var s = g.shout();
    var lost = 0;
    while lost < patience {
        if s.seen { lost = 0; } else { lost += 1; }
        s = g.step_toward(s.target.x, s.target.y);
    }
}

// The whole behaviour: the route, forever. The calls run the scripts above
// to their ends, each of their yields being one of this script's.
coro fn patrol(g: Guard&, route: const Point[:], rest: i64) {
    loop {
        for p in route {
            if g.walk_to(p.x, p.y) && g.look_around(rest) { continue; }
            g.alerts += 1;
            g.chase(3);
        }
    }
}

struct World { guards: Guard[2], intruder: Point, tick: i64 }

var world = World {
    guards: [
        Guard { name: 'A', at: Point { x: 1, y: 0 }, alerts: 0 },
        Guard { name: 'B', at: Point { x: 14, y: 4 }, alerts: 0 },
    ],
    intruder: Point { x: 8, y: -4 },
    tick:     0,
};

fn draw() {
    print("tick ", world.tick);
    let row = [0 as u8; WIDTH];
    for y in HEIGHT {
        for x in WIDTH {
            row[x] = if world.intruder.x == x && world.intruder.y == y { '@' } else { '.' };
            for &g in world.guards {
                guard g.at.x == x && g.at.y == y;
                row[x] = if row[x] == '@' { '*' } else { g.name };
            }
        }
        print("  ", row);
    }
}

// Runs the world for `ticks` ticks, the intruder walking `path` one step a
// tick and standing still after it.
fn run(scripts: patrol[:], path: const Point[:], ticks: i64) {
    for t in ticks {
        if world.tick < path.len {
            world.intruder.x += path[world.tick].x;
            world.intruder.y += path[world.tick].y;
        }
        for &s in scripts { resume(s); }
        world.tick += 1;
    }
}

fn main() {
    let route_a = [Point { x: 6, y: 0 }, Point { x: 6, y: 4 }, Point { x: 1, y: 4 }, Point { x: 1, y: 0 }];
    let route_b = [Point { x: 9, y: 4 }, Point { x: 14, y: 4 }];
    var scripts = [patrol { world.guards[0], route_a[..], 2 },
                   patrol { world.guards[1], route_b[..], 4 }];
    // The intruder drops in from the north and walks west along the middle.
    let south = [Point { x: 0, y: 1 }; 6];
    var path: Point[>..] = [];
    path.append(south[..]);
    for i in 6 { path.push(Point { x: -1, y: 0 }); }

    run(scripts[..], path[..], 6);
    draw();
    // A checkpoint: the world, and every script where it stands.
    let saved_world = world;
    let saved_scripts = scripts;
    run(scripts[..], path[..], 10);
    draw();
    print("alerts: A ", world.guards[0].alerts, ", B ", world.guards[1].alerts);

    // Back to the checkpoint, with an intruder that goes east instead, along
    // the row neither guard looks into.
    world = saved_world;
    scripts = saved_scripts;
    let east = [Point { x: 1, y: 0 }; 6];
    var other: Point[>..] = [];
    other.append(south[..]);
    other.append(east[..]);
    print("replay from tick ", world.tick);
    run(scripts[..], other[..], 10);
    draw();
    print("alerts: A ", world.guards[0].alerts, ", B ", world.guards[1].alerts);
}
