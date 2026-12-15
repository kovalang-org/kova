// Idiomatic Rust port of the final scene in "Ray Tracing in One Weekend", book 1.
// 200×112 pixels, 4 samples per pixel, depth 50, seed 42.
// Prints width, height and the FNV-1a checksum of the RGB bytes.

use std::ops::{Add, AddAssign, Mul, Neg, Sub};

#[derive(Clone, Copy)]
struct Vec3 {
    x: f64,
    y: f64,
    z: f64,
}

impl Vec3 {
    const ZERO: Self = Self::new(0.0, 0.0, 0.0);
    const ONE: Self = Self::new(1.0, 1.0, 1.0);

    const fn new(x: f64, y: f64, z: f64) -> Self {
        Self { x, y, z }
    }

    fn dot(self, rhs: Self) -> f64 {
        self.x * rhs.x + self.y * rhs.y + self.z * rhs.z
    }

    fn cross(self, rhs: Self) -> Self {
        Self::new(
            self.y * rhs.z - self.z * rhs.y,
            self.z * rhs.x - self.x * rhs.z,
            self.x * rhs.y - self.y * rhs.x,
        )
    }

    fn length_squared(self) -> f64 {
        self.dot(self)
    }

    fn length(self) -> f64 {
        self.length_squared().sqrt()
    }

    fn unit(self) -> Self {
        self * (1.0 / self.length())
    }

    fn near_zero(self) -> bool {
        let epsilon = 1e-8;
        self.x.abs() < epsilon && self.y.abs() < epsilon && self.z.abs() < epsilon
    }

    fn reflect(self, normal: Self) -> Self {
        self - normal * (2.0 * self.dot(normal))
    }

    fn refract(self, normal: Self, eta: f64) -> Self {
        let cos_theta = (-self).dot(normal).min(1.0);
        let perpendicular = (self + normal * cos_theta) * eta;
        let parallel = normal * -(1.0 - perpendicular.length_squared()).abs().sqrt();
        perpendicular + parallel
    }
}

impl Add for Vec3 {
    type Output = Self;

    fn add(self, rhs: Self) -> Self {
        Self::new(self.x + rhs.x, self.y + rhs.y, self.z + rhs.z)
    }
}

impl AddAssign for Vec3 {
    fn add_assign(&mut self, rhs: Self) {
        *self = *self + rhs;
    }
}

impl Sub for Vec3 {
    type Output = Self;

    fn sub(self, rhs: Self) -> Self {
        Self::new(self.x - rhs.x, self.y - rhs.y, self.z - rhs.z)
    }
}

impl Mul for Vec3 {
    type Output = Self;

    fn mul(self, rhs: Self) -> Self {
        Self::new(self.x * rhs.x, self.y * rhs.y, self.z * rhs.z)
    }
}

impl Mul<f64> for Vec3 {
    type Output = Self;

    fn mul(self, rhs: f64) -> Self {
        Self::new(self.x * rhs, self.y * rhs, self.z * rhs)
    }
}

impl Neg for Vec3 {
    type Output = Self;

    fn neg(self) -> Self {
        Self::new(-self.x, -self.y, -self.z)
    }
}

// xoshiro256** with SplitMix64 seeding.
struct Rng {
    a: u64,
    b: u64,
    c: u64,
    d: u64,
}

impl Rng {
    fn new(mut seed: u64) -> Self {
        Self {
            a: split_mix(&mut seed),
            b: split_mix(&mut seed),
            c: split_mix(&mut seed),
            d: split_mix(&mut seed),
        }
    }

    fn next_u64(&mut self) -> u64 {
        let n = self.b.wrapping_mul(5).rotate_left(7).wrapping_mul(9);
        let t = self.b << 17;
        self.c ^= self.a;
        self.d ^= self.b;
        self.b ^= self.c;
        self.a ^= self.d;
        self.c ^= t;
        self.d = self.d.rotate_left(45);
        n
    }

    fn next_f64(&mut self) -> f64 {
        (self.next_u64() >> 11) as f64 / 9007199254740992.0
    }

    fn between(&mut self, lo: f64, hi: f64) -> f64 {
        lo + (hi - lo) * self.next_f64()
    }
}

fn split_mix(s: &mut u64) -> u64 {
    *s = s.wrapping_add(0x9e3779b97f4a7c15);
    let mut z = *s;
    z = (z ^ (z >> 30)).wrapping_mul(0xbf58476d1ce4e5b9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94d049bb133111eb);
    z ^ (z >> 31)
}

fn random_vec(rng: &mut Rng, lo: f64, hi: f64) -> Vec3 {
    Vec3::new(
        rng.between(lo, hi),
        rng.between(lo, hi),
        rng.between(lo, hi),
    )
}

fn random_unit_vector(rng: &mut Rng) -> Vec3 {
    loop {
        let p = random_vec(rng, -1.0, 1.0);
        let length_squared = p.length_squared();
        if 1e-160 < length_squared && length_squared <= 1.0 {
            return p * (1.0 / length_squared.sqrt());
        }
    }
}

fn random_in_unit_disk(rng: &mut Rng) -> Vec3 {
    loop {
        let p = Vec3::new(rng.between(-1.0, 1.0), rng.between(-1.0, 1.0), 0.0);
        if p.length_squared() < 1.0 {
            return p;
        }
    }
}

#[derive(Clone, Copy)]
struct Ray {
    origin: Vec3,
    dir: Vec3,
}

impl Ray {
    fn at(self, t: f64) -> Vec3 {
        self.origin + self.dir * t
    }

    fn color(self, depth: u32, world: &[Sphere], rng: &mut Rng) -> Vec3 {
        if depth == 0 {
            return Vec3::ZERO;
        }
        if let Some(hit) = hit_world(world, self, 0.001, f64::INFINITY) {
            let Some((attenuation, scattered)) = hit.mat.scatter(self, &hit, rng) else {
                return Vec3::ZERO;
            };
            return attenuation * scattered.color(depth - 1, world, rng);
        }
        let a = 0.5 * (self.dir.unit().y + 1.0);
        Vec3::ONE * (1.0 - a) + Vec3::new(0.5, 0.7, 1.0) * a
    }
}

#[derive(Clone, Copy)]
enum Material {
    Lambertian { albedo: Vec3 },
    Metal { albedo: Vec3, fuzz: f64 },
    Dielectric { ri: f64 },
}

impl Material {
    fn scatter(self, incoming: Ray, hit: &HitRecord, rng: &mut Rng) -> Option<(Vec3, Ray)> {
        let (attenuation, dir) = match self {
            Self::Lambertian { albedo } => {
                let mut dir = hit.normal + random_unit_vector(rng);
                if dir.near_zero() {
                    dir = hit.normal;
                }
                (albedo, dir)
            }
            Self::Metal { albedo, fuzz } => {
                let reflected = incoming.dir.reflect(hit.normal);
                let dir = reflected.unit() + random_unit_vector(rng) * fuzz;
                if dir.dot(hit.normal) <= 0.0 {
                    return None;
                }
                (albedo, dir)
            }
            Self::Dielectric { ri } => {
                let ri = if hit.front_face { 1.0 / ri } else { ri };
                let unit_dir = incoming.dir.unit();
                let cos_theta = (-unit_dir).dot(hit.normal).min(1.0);
                let sin_theta = (1.0 - cos_theta * cos_theta).sqrt();
                let dir = if ri * sin_theta > 1.0 || reflectance(cos_theta, ri) > rng.next_f64() {
                    unit_dir.reflect(hit.normal)
                } else {
                    unit_dir.refract(hit.normal, ri)
                };
                (Vec3::ONE, dir)
            }
        };
        let scattered = Ray {
            origin: hit.point,
            dir,
        };
        Some((attenuation, scattered))
    }
}

// Schlick's approximation for reflection from glass.
fn reflectance(cosine: f64, ri: f64) -> f64 {
    let r0 = (1.0 - ri) / (1.0 + ri);
    let r0 = r0 * r0;
    let x = 1.0 - cosine;
    let x2 = x * x;
    r0 + (1.0 - r0) * (x2 * x2 * x)
}

struct Sphere {
    center: Vec3,
    radius: f64,
    mat: Material,
}

struct HitRecord {
    point: Vec3,
    normal: Vec3,
    mat: Material,
    t: f64,
    front_face: bool,
}

impl Sphere {
    fn hit(&self, ray: Ray, t_min: f64, t_max: f64) -> Option<HitRecord> {
        let oc = self.center - ray.origin;
        let a = ray.dir.length_squared();
        let h = ray.dir.dot(oc);
        let c = oc.length_squared() - self.radius * self.radius;
        let discriminant = h * h - a * c;
        if discriminant < 0.0 {
            return None;
        }
        let half_span = discriminant.sqrt();
        let mut root = (h - half_span) / a;
        if root <= t_min || t_max <= root {
            root = (h + half_span) / a;
            if root <= t_min || t_max <= root {
                return None;
            }
        }
        let point = ray.at(root);
        let outward = (point - self.center) * (1.0 / self.radius);
        let front_face = ray.dir.dot(outward) < 0.0;
        let normal = if front_face { outward } else { -outward };
        Some(HitRecord {
            point,
            normal,
            mat: self.mat,
            t: root,
            front_face,
        })
    }
}

fn hit_world(world: &[Sphere], ray: Ray, t_min: f64, t_max: f64) -> Option<HitRecord> {
    let mut nearest = None;
    let mut closest = t_max;
    for sphere in world {
        if let Some(hit) = sphere.hit(ray, t_min, closest) {
            closest = hit.t;
            nearest = Some(hit);
        }
    }
    nearest
}

fn random_scene(rng: &mut Rng) -> Vec<Sphere> {
    let mut world = Vec::with_capacity(600);
    world.push(Sphere {
        center: Vec3::new(0.0, -1000.0, 0.0),
        radius: 1000.0,
        mat: Material::Lambertian {
            albedo: Vec3::new(0.5, 0.5, 0.5),
        },
    });
    for a in -11..11 {
        for b in -11..11 {
            let choose = rng.next_f64();
            let x = f64::from(a) + 0.9 * rng.next_f64();
            let z = f64::from(b) + 0.9 * rng.next_f64();
            let center = Vec3::new(x, 0.2, z);
            if (center - Vec3::new(4.0, 0.2, 0.0)).length() <= 0.9 {
                continue;
            }
            let mat = if choose < 0.8 {
                let p = random_vec(rng, 0.0, 1.0);
                let q = random_vec(rng, 0.0, 1.0);
                Material::Lambertian { albedo: p * q }
            } else if choose < 0.95 {
                let albedo = random_vec(rng, 0.5, 1.0);
                let fuzz = rng.between(0.0, 0.5);
                Material::Metal { albedo, fuzz }
            } else {
                Material::Dielectric { ri: 1.5 }
            };
            world.push(Sphere {
                center,
                radius: 0.2,
                mat,
            });
        }
    }
    world.extend([
        Sphere {
            center: Vec3::new(0.0, 1.0, 0.0),
            radius: 1.0,
            mat: Material::Dielectric { ri: 1.5 },
        },
        Sphere {
            center: Vec3::new(-4.0, 1.0, 0.0),
            radius: 1.0,
            mat: Material::Lambertian {
                albedo: Vec3::new(0.4, 0.2, 0.1),
            },
        },
        Sphere {
            center: Vec3::new(4.0, 1.0, 0.0),
            radius: 1.0,
            mat: Material::Metal {
                albedo: Vec3::new(0.7, 0.6, 0.5),
                fuzz: 0.0,
            },
        },
    ]);
    world
}

struct Camera {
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
}

impl Camera {
    fn new(width: u32, height: u32, samples_per_pixel: u32, max_depth: u32) -> Self {
        let focus_distance = 10.0;
        let center = Vec3::new(13.0, 2.0, 3.0);
        let look_at = Vec3::ZERO;
        let up = Vec3::new(0.0, 1.0, 0.0);
        // Precomputed tan of half the vertical field of view (20°) and defocus angle (0.6°).
        let half_fov_tangent = 0.17632698070846498;
        let viewport_height = 2.0 * half_fov_tangent * focus_distance;
        let viewport_width = viewport_height * (f64::from(width) / f64::from(height));
        let w = (center - look_at).unit();
        let u = up.cross(w).unit();
        let v = w.cross(u);
        let viewport_u = u * viewport_width;
        let viewport_v = -v * viewport_height;
        let pixel_delta_u = viewport_u * (1.0 / f64::from(width));
        let pixel_delta_v = viewport_v * (1.0 / f64::from(height));
        let upper_left = center - w * focus_distance - viewport_u * 0.5 - viewport_v * 0.5;
        let pixel00 = upper_left + (pixel_delta_u + pixel_delta_v) * 0.5;
        let defocus_radius = focus_distance * 0.005236035605700127;
        Self {
            width,
            height,
            samples_per_pixel,
            max_depth,
            center,
            pixel00,
            pixel_delta_u,
            pixel_delta_v,
            defocus_disk_u: u * defocus_radius,
            defocus_disk_v: v * defocus_radius,
        }
    }

    fn sample_ray(&self, column: u32, row: u32, rng: &mut Rng) -> Ray {
        let dx = rng.next_f64() - 0.5;
        let dy = rng.next_f64() - 0.5;
        let sample = self.pixel00
            + self.pixel_delta_u * (f64::from(column) + dx)
            + self.pixel_delta_v * (f64::from(row) + dy);
        let p = random_in_unit_disk(rng);
        let origin = self.center + self.defocus_disk_u * p.x + self.defocus_disk_v * p.y;
        Ray {
            origin,
            dir: sample - origin,
        }
    }

    // Hash the pixels in row-major order without storing the image.
    fn render(&self, world: &[Sphere], rng: &mut Rng) -> u64 {
        let mut checksum = 0xcbf29ce484222325;
        let scale = 1.0 / f64::from(self.samples_per_pixel);
        for row in 0..self.height {
            for column in 0..self.width {
                let mut color = Vec3::ZERO;
                for _ in 0..self.samples_per_pixel {
                    let ray = self.sample_ray(column, row, rng);
                    color += ray.color(self.max_depth, world, rng);
                }
                let rgb = color * scale;
                for channel in [rgb.x, rgb.y, rgb.z] {
                    checksum = hash_byte(checksum, to_byte(channel));
                }
            }
        }
        checksum
    }
}

fn to_byte(linear: f64) -> u8 {
    let gamma = if linear > 0.0 { linear.sqrt() } else { 0.0 };
    (256.0 * gamma.clamp(0.0, 0.999)) as u8
}

fn hash_byte(checksum: u64, byte: u8) -> u64 {
    (checksum ^ u64::from(byte)).wrapping_mul(0x100000001b3)
}

fn main() {
    let mut rng = Rng::new(42);
    let world = random_scene(&mut rng);
    let camera = Camera::new(200, 112, 4, 50);
    let checksum = camera.render(&world, &mut rng);
    println!("{} {} {checksum}", camera.width, camera.height);
}
