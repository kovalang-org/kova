#![allow(
    clippy::excessive_precision,
    reason = "the Benchmarks Game's initial conditions, written digit for digit as in every port"
)]

use std::ops::{Add, AddAssign, Mul, Sub, SubAssign};

const SOLAR_MASS: f64 = 4.0 * std::f64::consts::PI * std::f64::consts::PI;
const DAYS_PER_YEAR: f64 = 365.24;
const STEPS: usize = 5_000_000;

#[derive(Clone, Copy, Default)]
struct Vec3 {
    x: f64,
    y: f64,
    z: f64,
}

impl Vec3 {
    fn new(x: f64, y: f64, z: f64) -> Self {
        Self { x, y, z }
    }

    fn length_squared(self) -> f64 {
        self.x * self.x + self.y * self.y + self.z * self.z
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

impl SubAssign for Vec3 {
    fn sub_assign(&mut self, rhs: Self) {
        *self = *self - rhs;
    }
}

impl Mul<f64> for Vec3 {
    type Output = Self;

    fn mul(self, rhs: f64) -> Self {
        Self::new(self.x * rhs, self.y * rhs, self.z * rhs)
    }
}

struct Body {
    position: Vec3,
    velocity: Vec3,
    mass: f64,
}

fn solar_system() -> [Body; 5] {
    [
        Body {
            // Sun
            position: Vec3::default(),
            velocity: Vec3::default(),
            mass: SOLAR_MASS,
        },
        Body {
            // Jupiter
            position: Vec3::new(
                4.84143144246472090e+00,
                -1.16032004402742839e+00,
                -1.03622044471123109e-01,
            ),
            velocity: Vec3::new(
                1.66007664274403694e-03,
                7.69901118419740425e-03,
                -6.90460016972063023e-05,
            ) * DAYS_PER_YEAR,
            mass: 9.54791938424326609e-04 * SOLAR_MASS,
        },
        Body {
            // Saturn
            position: Vec3::new(
                8.34336671824457987e+00,
                4.12479856412430479e+00,
                -4.03523417114321381e-01,
            ),
            velocity: Vec3::new(
                -2.76742510726862411e-03,
                4.99852801234917238e-03,
                2.30417297573763929e-05,
            ) * DAYS_PER_YEAR,
            mass: 2.85885980666130812e-04 * SOLAR_MASS,
        },
        Body {
            // Uranus
            position: Vec3::new(
                1.28943695621391310e+01,
                -1.51111514016986312e+01,
                -2.23307578892655734e-01,
            ),
            velocity: Vec3::new(
                2.96460137564761618e-03,
                2.37847173959480950e-03,
                -2.96589568540237556e-05,
            ) * DAYS_PER_YEAR,
            mass: 4.36624404335156298e-05 * SOLAR_MASS,
        },
        Body {
            // Neptune
            position: Vec3::new(
                1.53796971148509165e+01,
                -2.59193146099879641e+01,
                1.79258772950371181e-01,
            ),
            velocity: Vec3::new(
                2.68067772490389322e-03,
                1.62824170038242295e-03,
                -9.51592254519715870e-05,
            ) * DAYS_PER_YEAR,
            mass: 5.15138902046611451e-05 * SOLAR_MASS,
        },
    ]
}

fn offset_momentum(bodies: &mut [Body]) {
    let momentum = bodies
        .iter()
        .fold(Vec3::default(), |sum, body| sum + body.velocity * body.mass);
    bodies[0].velocity = Vec3::new(
        -momentum.x / SOLAR_MASS,
        -momentum.y / SOLAR_MASS,
        -momentum.z / SOLAR_MASS,
    );
}

fn advance(bodies: &mut [Body], dt: f64) {
    let mut remaining = &mut *bodies;
    while let Some((a, tail)) = remaining.split_first_mut() {
        for b in tail.iter_mut() {
            let delta = a.position - b.position;
            let distance = delta.length_squared().sqrt();
            let magnitude = dt / (distance * distance * distance);
            a.velocity -= delta * b.mass * magnitude;
            b.velocity += delta * a.mass * magnitude;
        }
        remaining = tail;
    }
    for body in bodies {
        body.position += body.velocity * dt;
    }
}

fn energy(bodies: &[Body]) -> f64 {
    let mut total = 0.0;
    for (i, a) in bodies.iter().enumerate() {
        total += 0.5 * a.mass * a.velocity.length_squared();
        for b in &bodies[i + 1..] {
            let distance = (a.position - b.position).length_squared().sqrt();
            total -= a.mass * b.mass / distance;
        }
    }
    total
}

fn main() {
    let mut bodies = solar_system();
    offset_momentum(&mut bodies);
    println!("{:.9}", energy(&bodies));
    for _ in 0..STEPS {
        advance(&mut bodies, 0.01);
    }
    println!("{:.9}", energy(&bodies));
}
