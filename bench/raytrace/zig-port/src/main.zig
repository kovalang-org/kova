//! The final scene of "Ray Tracing in One Weekend", book 1, in Zig: 200×112 pixels, 4 samples
//! per pixel, depth 50, seed 42. Prints width, height and the FNV-1a checksum of the RGB bytes.
//! Zig doesn't fuse multiplies and adds unless asked to.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Vec3 = struct {
    x: f64,
    y: f64,
    z: f64,

    const zero: Vec3 = .{ .x = 0, .y = 0, .z = 0 };
    const one: Vec3 = .{ .x = 1, .y = 1, .z = 1 };

    fn init(x: f64, y: f64, z: f64) Vec3 {
        return .{ .x = x, .y = y, .z = z };
    }

    fn add(a: Vec3, b: Vec3) Vec3 {
        return .init(a.x + b.x, a.y + b.y, a.z + b.z);
    }

    fn sub(a: Vec3, b: Vec3) Vec3 {
        return .init(a.x - b.x, a.y - b.y, a.z - b.z);
    }

    fn mul(a: Vec3, b: Vec3) Vec3 {
        return .init(a.x * b.x, a.y * b.y, a.z * b.z);
    }

    fn scale(v: Vec3, t: f64) Vec3 {
        return .init(v.x * t, v.y * t, v.z * t);
    }

    fn neg(v: Vec3) Vec3 {
        return .init(-v.x, -v.y, -v.z);
    }

    fn dot(a: Vec3, b: Vec3) f64 {
        return a.x * b.x + a.y * b.y + a.z * b.z;
    }

    fn cross(a: Vec3, b: Vec3) Vec3 {
        return .init(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x);
    }

    fn lengthSquared(v: Vec3) f64 {
        return v.dot(v);
    }

    fn length(v: Vec3) f64 {
        return @sqrt(v.lengthSquared());
    }

    fn unit(v: Vec3) Vec3 {
        return v.scale(1.0 / v.length());
    }

    fn nearZero(v: Vec3) bool {
        const epsilon = 1e-8;
        return @abs(v.x) < epsilon and @abs(v.y) < epsilon and @abs(v.z) < epsilon;
    }

    fn reflect(v: Vec3, normal: Vec3) Vec3 {
        return v.sub(normal.scale(2.0 * v.dot(normal)));
    }

    fn refract(v: Vec3, normal: Vec3, eta: f64) Vec3 {
        const cos_theta = @min(v.neg().dot(normal), 1.0);
        const perpendicular = v.add(normal.scale(cos_theta)).scale(eta);
        const parallel = normal.scale(-@sqrt(@abs(1.0 - perpendicular.lengthSquared())));
        return perpendicular.add(parallel);
    }
};

/// xoshiro256** with SplitMix64 seeding: the same numbers, from the same seed, in every
/// language. (std's `Random.Xoshiro256` is xoshiro256++, and its `float` takes other bits.)
const Rng = struct {
    s: [4]u64,

    fn init(seed: u64) Rng {
        var state = seed;
        var s: [4]u64 = undefined;
        for (&s) |*word| word.* = splitMix(&state);
        return .{ .s = s };
    }

    fn splitMix(state: *u64) u64 {
        state.* +%= 0x9e3779b97f4a7c15;
        var z = state.*;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    fn next(self: *Rng) u64 {
        const s = &self.s;
        const result = std.math.rotl(u64, s[1] *% 5, 7) *% 9;
        const t = s[1] << 17;
        s[2] ^= s[0];
        s[3] ^= s[1];
        s[1] ^= s[2];
        s[0] ^= s[3];
        s[2] ^= t;
        s[3] = std.math.rotl(u64, s[3], 45);
        return result;
    }

    /// A float in [0, 1) from the top 53 bits.
    fn float(self: *Rng) f64 {
        return @as(f64, @floatFromInt(self.next() >> 11)) / 9007199254740992.0;
    }

    fn between(self: *Rng, lo: f64, hi: f64) f64 {
        return lo + (hi - lo) * self.float();
    }

    fn vec(self: *Rng, lo: f64, hi: f64) Vec3 {
        const x = self.between(lo, hi);
        const y = self.between(lo, hi);
        const z = self.between(lo, hi);
        return .init(x, y, z);
    }

    fn unitVector(self: *Rng) Vec3 {
        while (true) {
            const p = self.vec(-1.0, 1.0);
            const length_squared = p.lengthSquared();
            if (1e-160 < length_squared and length_squared <= 1.0) {
                return p.scale(1.0 / @sqrt(length_squared));
            }
        }
    }

    fn inUnitDisk(self: *Rng) Vec3 {
        while (true) {
            const x = self.between(-1.0, 1.0);
            const y = self.between(-1.0, 1.0);
            const p: Vec3 = .init(x, y, 0.0);
            if (p.lengthSquared() < 1.0) return p;
        }
    }
};

const Ray = struct {
    origin: Vec3,
    direction: Vec3,

    fn at(self: Ray, t: f64) Vec3 {
        return self.origin.add(self.direction.scale(t));
    }
};

/// What a ray that hits a surface does next: its color is `attenuation` times that of
/// `scattered`.
const Scatter = struct {
    attenuation: Vec3,
    scattered: Ray,
};

const Material = union(enum) {
    lambertian: struct { albedo: Vec3 },
    metal: struct { albedo: Vec3, fuzz: f64 },
    dielectric: struct { refraction_index: f64 },

    fn scatter(self: Material, in: Ray, hit: Hit, rng: *Rng) ?Scatter {
        switch (self) {
            .lambertian => |m| {
                var direction = hit.normal.add(rng.unitVector());
                if (direction.nearZero()) direction = hit.normal;
                return .{ .attenuation = m.albedo, .scattered = .{ .origin = hit.point, .direction = direction } };
            },
            .metal => |m| {
                const reflected = in.direction.reflect(hit.normal);
                const direction = reflected.unit().add(rng.unitVector().scale(m.fuzz));
                if (direction.dot(hit.normal) <= 0.0) return null;
                return .{ .attenuation = m.albedo, .scattered = .{ .origin = hit.point, .direction = direction } };
            },
            .dielectric => |m| {
                const ri = if (hit.front_face) 1.0 / m.refraction_index else m.refraction_index;
                const unit_direction = in.direction.unit();
                const cos_theta = @min(unit_direction.neg().dot(hit.normal), 1.0);
                const sin_theta = @sqrt(1.0 - cos_theta * cos_theta);
                const direction = if (ri * sin_theta > 1.0 or reflectance(cos_theta, ri) > rng.float())
                    unit_direction.reflect(hit.normal)
                else
                    unit_direction.refract(hit.normal, ri);
                return .{ .attenuation = Vec3.one, .scattered = .{ .origin = hit.point, .direction = direction } };
            },
        }
    }
};

/// Schlick's approximation for reflection from glass.
fn reflectance(cosine: f64, refraction_index: f64) f64 {
    var r0 = (1.0 - refraction_index) / (1.0 + refraction_index);
    r0 = r0 * r0;
    const x = 1.0 - cosine;
    const x2 = x * x;
    return r0 + (1.0 - r0) * (x2 * x2 * x);
}

const Hit = struct {
    point: Vec3,
    normal: Vec3,
    material: Material,
    t: f64,
    front_face: bool,
};

const Sphere = struct {
    center: Vec3,
    radius: f64,
    material: Material,

    fn hit(self: Sphere, ray: Ray, t_min: f64, t_max: f64) ?Hit {
        const oc = self.center.sub(ray.origin);
        const a = ray.direction.lengthSquared();
        const h = ray.direction.dot(oc);
        const c = oc.lengthSquared() - self.radius * self.radius;
        const discriminant = h * h - a * c;
        if (discriminant < 0.0) return null;
        const half_span = @sqrt(discriminant);
        var root = (h - half_span) / a;
        if (root <= t_min or t_max <= root) {
            root = (h + half_span) / a;
            if (root <= t_min or t_max <= root) return null;
        }
        const point = ray.at(root);
        const outward = point.sub(self.center).scale(1.0 / self.radius);
        const front_face = ray.direction.dot(outward) < 0.0;
        return .{
            .point = point,
            .normal = if (front_face) outward else outward.neg(),
            .material = self.material,
            .t = root,
            .front_face = front_face,
        };
    }
};

fn hitWorld(world: []const Sphere, ray: Ray, t_min: f64, t_max: f64) ?Hit {
    var nearest: ?Hit = null;
    var closest = t_max;
    for (world) |sphere| {
        if (sphere.hit(ray, t_min, closest)) |hit| {
            closest = hit.t;
            nearest = hit;
        }
    }
    return nearest;
}

fn rayColor(ray: Ray, depth: u32, world: []const Sphere, rng: *Rng) Vec3 {
    if (depth == 0) return Vec3.zero;
    if (hitWorld(world, ray, 0.001, std.math.inf(f64))) |hit| {
        const s = hit.material.scatter(ray, hit, rng) orelse return Vec3.zero;
        return s.attenuation.mul(rayColor(s.scattered, depth - 1, world, rng));
    }
    const a = 0.5 * (ray.direction.unit().y + 1.0);
    return Vec3.one.scale(1.0 - a).add(Vec3.init(0.5, 0.7, 1.0).scale(a));
}

/// The book's scene: a ground sphere, a grid of small random spheres and three large ones. The
/// caller owns the returned list.
fn randomScene(gpa: Allocator, rng: *Rng) !std.ArrayList(Sphere) {
    var world: std.ArrayList(Sphere) = try .initCapacity(gpa, 22 * 22 + 4);
    errdefer world.deinit(gpa);
    world.appendAssumeCapacity(.{
        .center = .init(0.0, -1000.0, 0.0),
        .radius = 1000.0,
        .material = .{ .lambertian = .{ .albedo = .init(0.5, 0.5, 0.5) } },
    });
    var a: i32 = -11;
    while (a < 11) : (a += 1) {
        var b: i32 = -11;
        while (b < 11) : (b += 1) {
            const choose = rng.float();
            const x = @as(f64, @floatFromInt(a)) + 0.9 * rng.float();
            const z = @as(f64, @floatFromInt(b)) + 0.9 * rng.float();
            const center: Vec3 = .init(x, 0.2, z);
            if (center.sub(.init(4.0, 0.2, 0.0)).length() <= 0.9) continue;
            const material: Material = if (choose < 0.8) blk: {
                const p = rng.vec(0.0, 1.0);
                const q = rng.vec(0.0, 1.0);
                break :blk .{ .lambertian = .{ .albedo = p.mul(q) } };
            } else if (choose < 0.95) blk: {
                const albedo = rng.vec(0.5, 1.0);
                const fuzz = rng.between(0.0, 0.5);
                break :blk .{ .metal = .{ .albedo = albedo, .fuzz = fuzz } };
            } else .{ .dielectric = .{ .refraction_index = 1.5 } };
            world.appendAssumeCapacity(.{ .center = center, .radius = 0.2, .material = material });
        }
    }
    world.appendSliceAssumeCapacity(&.{
        .{ .center = .init(0.0, 1.0, 0.0), .radius = 1.0, .material = .{ .dielectric = .{ .refraction_index = 1.5 } } },
        .{ .center = .init(-4.0, 1.0, 0.0), .radius = 1.0, .material = .{ .lambertian = .{ .albedo = .init(0.4, 0.2, 0.1) } } },
        .{ .center = .init(4.0, 1.0, 0.0), .radius = 1.0, .material = .{ .metal = .{ .albedo = .init(0.7, 0.6, 0.5), .fuzz = 0.0 } } },
    });
    return world;
}

const Camera = struct {
    width: u32,
    height: u32,
    samples_per_pixel: u32,
    max_depth: u32,
    center: Vec3,
    pixel00: Vec3,
    pixel_delta_u: Vec3,
    pixel_delta_v: Vec3,
    defocus_disk_u: Vec3,
    defocus_disk_v: Vec3,

    fn init(width: u32, height: u32, samples_per_pixel: u32, max_depth: u32) Camera {
        const focus_distance = 10.0;
        const center: Vec3 = .init(13.0, 2.0, 3.0);
        const look_at = Vec3.zero;
        const up: Vec3 = .init(0.0, 1.0, 0.0);
        // Precomputed tan of half the vertical field of view (20°) and of the defocus angle (0.6°).
        const half_fov_tangent = 0.17632698070846498;
        const w_f: f64 = @floatFromInt(width);
        const h_f: f64 = @floatFromInt(height);
        const viewport_height = 2.0 * half_fov_tangent * focus_distance;
        const viewport_width = viewport_height * (w_f / h_f);
        const w = center.sub(look_at).unit();
        const u = up.cross(w).unit();
        const v = w.cross(u);
        const viewport_u = u.scale(viewport_width);
        const viewport_v = v.neg().scale(viewport_height);
        const pixel_delta_u = viewport_u.scale(1.0 / w_f);
        const pixel_delta_v = viewport_v.scale(1.0 / h_f);
        const upper_left = center.sub(w.scale(focus_distance)).sub(viewport_u.scale(0.5)).sub(viewport_v.scale(0.5));
        const defocus_radius = focus_distance * 0.005236035605700127;
        return .{
            .width = width,
            .height = height,
            .samples_per_pixel = samples_per_pixel,
            .max_depth = max_depth,
            .center = center,
            .pixel00 = upper_left.add(pixel_delta_u.add(pixel_delta_v).scale(0.5)),
            .pixel_delta_u = pixel_delta_u,
            .pixel_delta_v = pixel_delta_v,
            .defocus_disk_u = u.scale(defocus_radius),
            .defocus_disk_v = v.scale(defocus_radius),
        };
    }

    fn sampleRay(self: Camera, column: u32, row: u32, rng: *Rng) Ray {
        const dx = rng.float() - 0.5;
        const dy = rng.float() - 0.5;
        const column_f: f64 = @floatFromInt(column);
        const row_f: f64 = @floatFromInt(row);
        const sample = self.pixel00.add(self.pixel_delta_u.scale(column_f + dx)).add(self.pixel_delta_v.scale(row_f + dy));
        const p = rng.inUnitDisk();
        const origin = self.center.add(self.defocus_disk_u.scale(p.x)).add(self.defocus_disk_v.scale(p.y));
        return .{ .origin = origin, .direction = sample.sub(origin) };
    }

    /// Hashes the pixels in row-major order without storing the image.
    fn render(self: Camera, world: []const Sphere, rng: *Rng) u64 {
        var checksum: u64 = 0xcbf29ce484222325;
        const scale = 1.0 / @as(f64, @floatFromInt(self.samples_per_pixel));
        for (0..self.height) |row| {
            for (0..self.width) |column| {
                var color = Vec3.zero;
                for (0..self.samples_per_pixel) |_| {
                    const ray = self.sampleRay(@intCast(column), @intCast(row), rng);
                    color = color.add(rayColor(ray, self.max_depth, world, rng));
                }
                const rgb = color.scale(scale);
                for ([_]f64{ rgb.x, rgb.y, rgb.z }) |channel| {
                    checksum = (checksum ^ toByte(channel)) *% 0x100000001b3;
                }
            }
        }
        return checksum;
    }
};

fn toByte(linear: f64) u8 {
    const gamma = if (linear > 0.0) @sqrt(linear) else 0.0;
    return @intFromFloat(256.0 * std.math.clamp(gamma, 0.0, 0.999));
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    var rng: Rng = .init(42);
    var world = try randomScene(gpa, &rng);
    defer world.deinit(gpa);
    const camera: Camera = .init(200, 112, 4, 50);
    const checksum = camera.render(world.items, &rng);

    var stdout_buffer: [64]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &stdout_buffer);
    const stdout = &stdout_writer.interface;
    try stdout.print("{d} {d} {d}\n", .{ camera.width, camera.height, checksum });
    try stdout.flush();
}
