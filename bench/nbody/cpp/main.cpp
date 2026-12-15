// n-body, from the Computer Language Benchmarks Game: the Jovian planets orbiting the Sun,
// advanced 5,000,000 steps; prints the system's energy before and after. Build without FP
// contraction.
#include <array>
#include <cmath>
#include <cstddef>
#include <iomanip>
#include <iostream>
#include <numbers>

namespace {

constexpr double solar_mass = 4.0 * std::numbers::pi * std::numbers::pi;
constexpr double days_per_year = 365.24;
constexpr int steps = 5'000'000;

struct Vec3 {
    double x = 0;
    double y = 0;
    double z = 0;

    Vec3& operator+=(const Vec3& v) {
        x += v.x;
        y += v.y;
        z += v.z;
        return *this;
    }
    Vec3& operator-=(const Vec3& v) {
        x -= v.x;
        y -= v.y;
        z -= v.z;
        return *this;
    }

    double length_squared() const { return x * x + y * y + z * z; }
};

Vec3 operator-(const Vec3& a, const Vec3& b) { return {a.x - b.x, a.y - b.y, a.z - b.z}; }
Vec3 operator*(const Vec3& v, double t) { return {v.x * t, v.y * t, v.z * t}; }

struct Body {
    Vec3 position;
    Vec3 velocity;
    double mass;
};

using System = std::array<Body, 5>;

System solar_system() {
    return {{
        // Sun
        {{}, {}, solar_mass},
        // Jupiter
        {{4.84143144246472090e+00, -1.16032004402742839e+00, -1.03622044471123109e-01},
         Vec3{1.66007664274403694e-03, 7.69901118419740425e-03, -6.90460016972063023e-05} * days_per_year,
         9.54791938424326609e-04 * solar_mass},
        // Saturn
        {{8.34336671824457987e+00, 4.12479856412430479e+00, -4.03523417114321381e-01},
         Vec3{-2.76742510726862411e-03, 4.99852801234917238e-03, 2.30417297573763929e-05} * days_per_year,
         2.85885980666130812e-04 * solar_mass},
        // Uranus
        {{1.28943695621391310e+01, -1.51111514016986312e+01, -2.23307578892655734e-01},
         Vec3{2.96460137564761618e-03, 2.37847173959480950e-03, -2.96589568540237556e-05} * days_per_year,
         4.36624404335156298e-05 * solar_mass},
        // Neptune
        {{1.53796971148509165e+01, -2.59193146099879641e+01, 1.79258772950371181e-01},
         Vec3{2.68067772490389322e-03, 1.62824170038242295e-03, -9.51592254519715870e-05} * days_per_year,
         5.15138902046611451e-05 * solar_mass},
    }};
}

void offset_momentum(System& bodies) {
    Vec3 momentum;
    for (const Body& body : bodies) {
        momentum += body.velocity * body.mass;
    }
    bodies[0].velocity = {-momentum.x / solar_mass, -momentum.y / solar_mass, -momentum.z / solar_mass};
}

void advance(System& bodies, double dt) {
    for (std::size_t i = 0; i < bodies.size(); ++i) {
        Body& a = bodies[i];
        for (std::size_t j = i + 1; j < bodies.size(); ++j) {
            Body& b = bodies[j];
            Vec3 delta = a.position - b.position;
            double distance = std::sqrt(delta.length_squared());
            double magnitude = dt / (distance * distance * distance);
            a.velocity -= delta * b.mass * magnitude;
            b.velocity += delta * a.mass * magnitude;
        }
    }
    for (Body& body : bodies) {
        body.position += body.velocity * dt;
    }
}

double energy(const System& bodies) {
    double total = 0.0;
    for (std::size_t i = 0; i < bodies.size(); ++i) {
        const Body& a = bodies[i];
        total += 0.5 * a.mass * a.velocity.length_squared();
        for (std::size_t j = i + 1; j < bodies.size(); ++j) {
            const Body& b = bodies[j];
            double distance = std::sqrt((a.position - b.position).length_squared());
            total -= a.mass * b.mass / distance;
        }
    }
    return total;
}

}  // namespace

int main() {
    System bodies = solar_system();
    offset_momentum(bodies);
    std::cout << std::fixed << std::setprecision(9) << energy(bodies) << '\n';
    for (int i = 0; i < steps; ++i) {
        advance(bodies, 0.01);
    }
    std::cout << energy(bodies) << '\n';
}
