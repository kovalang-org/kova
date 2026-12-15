//! n-body, from the Computer Language Benchmarks Game: the Jovian planets orbiting the Sun,
//! advanced 5,000,000 steps; prints the system's energy before and after.

const std = @import("std");

const solar_mass = 4.0 * std.math.pi * std.math.pi;
const days_per_year = 365.24;
const steps = 5_000_000;

const Vec3 = struct {
    x: f64 = 0,
    y: f64 = 0,
    z: f64 = 0,

    fn init(x: f64, y: f64, z: f64) Vec3 {
        return .{ .x = x, .y = y, .z = z };
    }

    fn add(a: Vec3, b: Vec3) Vec3 {
        return .init(a.x + b.x, a.y + b.y, a.z + b.z);
    }

    fn sub(a: Vec3, b: Vec3) Vec3 {
        return .init(a.x - b.x, a.y - b.y, a.z - b.z);
    }

    fn scale(v: Vec3, t: f64) Vec3 {
        return .init(v.x * t, v.y * t, v.z * t);
    }

    fn lengthSquared(v: Vec3) f64 {
        return v.x * v.x + v.y * v.y + v.z * v.z;
    }
};

const Body = struct {
    position: Vec3,
    velocity: Vec3,
    mass: f64,
};

fn solarSystem() [5]Body {
    return .{
        // Sun
        .{ .position = .{}, .velocity = .{}, .mass = solar_mass },
        // Jupiter
        .{
            .position = .init(4.84143144246472090e+00, -1.16032004402742839e+00, -1.03622044471123109e-01),
            .velocity = Vec3.init(1.66007664274403694e-03, 7.69901118419740425e-03, -6.90460016972063023e-05).scale(days_per_year),
            .mass = 9.54791938424326609e-04 * solar_mass,
        },
        // Saturn
        .{
            .position = .init(8.34336671824457987e+00, 4.12479856412430479e+00, -4.03523417114321381e-01),
            .velocity = Vec3.init(-2.76742510726862411e-03, 4.99852801234917238e-03, 2.30417297573763929e-05).scale(days_per_year),
            .mass = 2.85885980666130812e-04 * solar_mass,
        },
        // Uranus
        .{
            .position = .init(1.28943695621391310e+01, -1.51111514016986312e+01, -2.23307578892655734e-01),
            .velocity = Vec3.init(2.96460137564761618e-03, 2.37847173959480950e-03, -2.96589568540237556e-05).scale(days_per_year),
            .mass = 4.36624404335156298e-05 * solar_mass,
        },
        // Neptune
        .{
            .position = .init(1.53796971148509165e+01, -2.59193146099879641e+01, 1.79258772950371181e-01),
            .velocity = Vec3.init(2.68067772490389322e-03, 1.62824170038242295e-03, -9.51592254519715870e-05).scale(days_per_year),
            .mass = 5.15138902046611451e-05 * solar_mass,
        },
    };
}

fn offsetMomentum(bodies: []Body) void {
    var momentum: Vec3 = .{};
    for (bodies) |body| {
        momentum = momentum.add(body.velocity.scale(body.mass));
    }
    bodies[0].velocity = .init(-momentum.x / solar_mass, -momentum.y / solar_mass, -momentum.z / solar_mass);
}

fn advance(bodies: []Body, dt: f64) void {
    for (bodies, 0..) |*a, i| {
        for (bodies[i + 1 ..]) |*b| {
            const delta = a.position.sub(b.position);
            const distance = @sqrt(delta.lengthSquared());
            const magnitude = dt / (distance * distance * distance);
            a.velocity = a.velocity.sub(delta.scale(b.mass).scale(magnitude));
            b.velocity = b.velocity.add(delta.scale(a.mass).scale(magnitude));
        }
    }
    for (bodies) |*body| {
        body.position = body.position.add(body.velocity.scale(dt));
    }
}

fn energy(bodies: []const Body) f64 {
    var total: f64 = 0.0;
    for (bodies, 0..) |a, i| {
        total += 0.5 * a.mass * a.velocity.lengthSquared();
        for (bodies[i + 1 ..]) |b| {
            const distance = @sqrt(a.position.sub(b.position).lengthSquared());
            total -= a.mass * b.mass / distance;
        }
    }
    return total;
}

pub fn main(init: std.process.Init) !void {
    var stdout_buffer: [64]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &stdout_buffer);
    const stdout = &stdout_writer.interface;

    var bodies = solarSystem();
    offsetMomentum(&bodies);
    try stdout.print("{d:.9}\n", .{energy(&bodies)});
    for (0..steps) |_| {
        advance(&bodies, 0.01);
    }
    try stdout.print("{d:.9}\n", .{energy(&bodies)});
    try stdout.flush();
}
