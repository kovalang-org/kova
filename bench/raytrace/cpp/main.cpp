// The final scene of "Ray Tracing in One Weekend", book 1, in C++: 200×112 pixels, 4 samples per
// pixel, depth 50, seed 42. Prints width, height and the FNV-1a checksum of the RGB bytes. Build
// without FP contraction.
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <iostream>
#include <limits>
#include <optional>
#include <variant>
#include <vector>

namespace {

struct Vec3 {
    double x = 0;
    double y = 0;
    double z = 0;

    Vec3 operator-() const { return {-x, -y, -z}; }
    Vec3& operator+=(const Vec3& v) {
        x += v.x;
        y += v.y;
        z += v.z;
        return *this;
    }

    double length_squared() const { return x * x + y * y + z * z; }
    double length() const { return std::sqrt(length_squared()); }

    bool near_zero() const {
        constexpr double epsilon = 1e-8;
        return std::fabs(x) < epsilon && std::fabs(y) < epsilon && std::fabs(z) < epsilon;
    }
};

Vec3 operator+(const Vec3& a, const Vec3& b) { return {a.x + b.x, a.y + b.y, a.z + b.z}; }
Vec3 operator-(const Vec3& a, const Vec3& b) { return {a.x - b.x, a.y - b.y, a.z - b.z}; }
Vec3 operator*(const Vec3& a, const Vec3& b) { return {a.x * b.x, a.y * b.y, a.z * b.z}; }
Vec3 operator*(const Vec3& v, double t) { return {v.x * t, v.y * t, v.z * t}; }

double dot(const Vec3& a, const Vec3& b) { return a.x * b.x + a.y * b.y + a.z * b.z; }

Vec3 cross(const Vec3& a, const Vec3& b) {
    return {a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x};
}

Vec3 unit_vector(const Vec3& v) { return v * (1.0 / v.length()); }

Vec3 reflect(const Vec3& v, const Vec3& normal) { return v - normal * (2.0 * dot(v, normal)); }

Vec3 refract(const Vec3& v, const Vec3& normal, double eta) {
    double cos_theta = std::min(dot(-v, normal), 1.0);
    Vec3 perpendicular = (v + normal * cos_theta) * eta;
    Vec3 parallel = normal * -std::sqrt(std::fabs(1.0 - perpendicular.length_squared()));
    return perpendicular + parallel;
}

// xoshiro256** with SplitMix64 seeding: the same numbers, from the same seed, in every language.
class Rng {
public:
    explicit Rng(std::uint64_t seed) {
        a_ = split_mix(seed);
        b_ = split_mix(seed);
        c_ = split_mix(seed);
        d_ = split_mix(seed);
    }

    std::uint64_t next_u64() {
        std::uint64_t result = rotl(b_ * 5, 7) * 9;
        std::uint64_t t = b_ << 17;
        c_ ^= a_;
        d_ ^= b_;
        b_ ^= c_;
        a_ ^= d_;
        c_ ^= t;
        d_ = rotl(d_, 45);
        return result;
    }

    // A double in [0, 1) from the top 53 bits.
    double next_double() { return static_cast<double>(next_u64() >> 11) / 9007199254740992.0; }

    double between(double lo, double hi) { return lo + (hi - lo) * next_double(); }

private:
    static std::uint64_t split_mix(std::uint64_t& state) {
        state += 0x9e3779b97f4a7c15;
        std::uint64_t z = state;
        z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) * 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    static std::uint64_t rotl(std::uint64_t x, int k) { return (x << k) | (x >> (64 - k)); }

    std::uint64_t a_, b_, c_, d_;
};

Vec3 random_vec(Rng& rng, double lo, double hi) {
    double x = rng.between(lo, hi);
    double y = rng.between(lo, hi);
    double z = rng.between(lo, hi);
    return {x, y, z};
}

Vec3 random_unit_vector(Rng& rng) {
    while (true) {
        Vec3 p = random_vec(rng, -1.0, 1.0);
        double length_squared = p.length_squared();
        if (1e-160 < length_squared && length_squared <= 1.0) {
            return p * (1.0 / std::sqrt(length_squared));
        }
    }
}

Vec3 random_in_unit_disk(Rng& rng) {
    while (true) {
        double x = rng.between(-1.0, 1.0);
        double y = rng.between(-1.0, 1.0);
        Vec3 p{x, y, 0.0};
        if (p.length_squared() < 1.0) {
            return p;
        }
    }
}

struct Ray {
    Vec3 origin;
    Vec3 direction;

    Vec3 at(double t) const { return origin + direction * t; }
};

struct HitRecord;

// What a ray that hits a surface does next: its color is `attenuation` times that of `scattered`.
struct Scatter {
    Vec3 attenuation;
    Ray scattered;
};

struct Lambertian {
    Vec3 albedo;

    std::optional<Scatter> scatter(const Ray& in, const HitRecord& hit, Rng& rng) const;
};

struct Metal {
    Vec3 albedo;
    double fuzz;

    std::optional<Scatter> scatter(const Ray& in, const HitRecord& hit, Rng& rng) const;
};

struct Dielectric {
    double refraction_index;

    std::optional<Scatter> scatter(const Ray& in, const HitRecord& hit, Rng& rng) const;
};

using Material = std::variant<Lambertian, Metal, Dielectric>;

struct HitRecord {
    Vec3 point;
    Vec3 normal;
    const Material* material;
    double t;
    bool front_face;
};

std::optional<Scatter> Lambertian::scatter(const Ray&, const HitRecord& hit, Rng& rng) const {
    Vec3 direction = hit.normal + random_unit_vector(rng);
    if (direction.near_zero()) {
        direction = hit.normal;
    }
    return Scatter{albedo, {hit.point, direction}};
}

std::optional<Scatter> Metal::scatter(const Ray& in, const HitRecord& hit, Rng& rng) const {
    Vec3 reflected = reflect(in.direction, hit.normal);
    Vec3 direction = unit_vector(reflected) + random_unit_vector(rng) * fuzz;
    if (dot(direction, hit.normal) <= 0.0) {
        return std::nullopt;
    }
    return Scatter{albedo, {hit.point, direction}};
}

// Schlick's approximation for reflection from glass.
double reflectance(double cosine, double refraction_index) {
    double r0 = (1.0 - refraction_index) / (1.0 + refraction_index);
    r0 = r0 * r0;
    double x = 1.0 - cosine;
    double x2 = x * x;
    return r0 + (1.0 - r0) * (x2 * x2 * x);
}

std::optional<Scatter> Dielectric::scatter(const Ray& in, const HitRecord& hit, Rng& rng) const {
    double ri = hit.front_face ? 1.0 / refraction_index : refraction_index;
    Vec3 unit_direction = unit_vector(in.direction);
    double cos_theta = std::min(dot(-unit_direction, hit.normal), 1.0);
    double sin_theta = std::sqrt(1.0 - cos_theta * cos_theta);
    Vec3 direction = ri * sin_theta > 1.0 || reflectance(cos_theta, ri) > rng.next_double()
                         ? reflect(unit_direction, hit.normal)
                         : refract(unit_direction, hit.normal, ri);
    return Scatter{{1.0, 1.0, 1.0}, {hit.point, direction}};
}

struct Sphere {
    Vec3 center;
    double radius;
    Material material;

    std::optional<HitRecord> hit(const Ray& ray, double t_min, double t_max) const {
        Vec3 oc = center - ray.origin;
        double a = ray.direction.length_squared();
        double h = dot(ray.direction, oc);
        double c = oc.length_squared() - radius * radius;
        double discriminant = h * h - a * c;
        if (discriminant < 0.0) {
            return std::nullopt;
        }
        double half_span = std::sqrt(discriminant);
        double root = (h - half_span) / a;
        if (root <= t_min || t_max <= root) {
            root = (h + half_span) / a;
            if (root <= t_min || t_max <= root) {
                return std::nullopt;
            }
        }
        Vec3 point = ray.at(root);
        Vec3 outward = (point - center) * (1.0 / radius);
        bool front_face = dot(ray.direction, outward) < 0.0;
        return HitRecord{point, front_face ? outward : -outward, &material, root, front_face};
    }
};

std::optional<HitRecord> hit_world(const std::vector<Sphere>& world, const Ray& ray, double t_min,
                                   double t_max) {
    std::optional<HitRecord> nearest;
    double closest = t_max;
    for (const Sphere& sphere : world) {
        if (auto hit = sphere.hit(ray, t_min, closest)) {
            closest = hit->t;
            nearest = hit;
        }
    }
    return nearest;
}

Vec3 ray_color(const Ray& ray, int depth, const std::vector<Sphere>& world, Rng& rng) {
    if (depth == 0) {
        return {};
    }
    if (auto hit = hit_world(world, ray, 0.001, std::numeric_limits<double>::infinity())) {
        auto scatter = std::visit([&](const auto& m) { return m.scatter(ray, *hit, rng); }, *hit->material);
        if (!scatter) {
            return {};
        }
        return scatter->attenuation * ray_color(scatter->scattered, depth - 1, world, rng);
    }
    double a = 0.5 * (unit_vector(ray.direction).y + 1.0);
    return Vec3{1.0, 1.0, 1.0} * (1.0 - a) + Vec3{0.5, 0.7, 1.0} * a;
}

std::vector<Sphere> random_scene(Rng& rng) {
    std::vector<Sphere> world;
    world.push_back({{0.0, -1000.0, 0.0}, 1000.0, Lambertian{{0.5, 0.5, 0.5}}});
    for (int a = -11; a < 11; ++a) {
        for (int b = -11; b < 11; ++b) {
            double choose = rng.next_double();
            double x = a + 0.9 * rng.next_double();
            double z = b + 0.9 * rng.next_double();
            Vec3 center{x, 0.2, z};
            if ((center - Vec3{4.0, 0.2, 0.0}).length() <= 0.9) {
                continue;
            }
            Material material;
            if (choose < 0.8) {
                Vec3 p = random_vec(rng, 0.0, 1.0);
                Vec3 q = random_vec(rng, 0.0, 1.0);
                material = Lambertian{p * q};
            } else if (choose < 0.95) {
                Vec3 albedo = random_vec(rng, 0.5, 1.0);
                double fuzz = rng.between(0.0, 0.5);
                material = Metal{albedo, fuzz};
            } else {
                material = Dielectric{1.5};
            }
            world.push_back({center, 0.2, material});
        }
    }
    world.push_back({{0.0, 1.0, 0.0}, 1.0, Dielectric{1.5}});
    world.push_back({{-4.0, 1.0, 0.0}, 1.0, Lambertian{{0.4, 0.2, 0.1}}});
    world.push_back({{4.0, 1.0, 0.0}, 1.0, Metal{{0.7, 0.6, 0.5}, 0.0}});
    return world;
}

std::uint8_t to_byte(double linear) {
    double gamma = linear > 0.0 ? std::sqrt(linear) : 0.0;
    return static_cast<std::uint8_t>(256.0 * std::clamp(gamma, 0.0, 0.999));
}

class Camera {
public:
    Camera(int width, int height, int samples_per_pixel, int max_depth)
        : width_(width), height_(height), samples_per_pixel_(samples_per_pixel), max_depth_(max_depth) {
        constexpr double focus_distance = 10.0;
        Vec3 look_at{0.0, 0.0, 0.0};
        Vec3 up{0.0, 1.0, 0.0};
        // Precomputed tan of half the vertical field of view (20°) and of the defocus angle (0.6°).
        constexpr double half_fov_tangent = 0.17632698070846498;
        double viewport_height = 2.0 * half_fov_tangent * focus_distance;
        double viewport_width = viewport_height * (static_cast<double>(width) / height);
        Vec3 w = unit_vector(center_ - look_at);
        Vec3 u = unit_vector(cross(up, w));
        Vec3 v = cross(w, u);
        Vec3 viewport_u = u * viewport_width;
        Vec3 viewport_v = -v * viewport_height;
        pixel_delta_u_ = viewport_u * (1.0 / width);
        pixel_delta_v_ = viewport_v * (1.0 / height);
        Vec3 upper_left = center_ - w * focus_distance - viewport_u * 0.5 - viewport_v * 0.5;
        pixel00_ = upper_left + (pixel_delta_u_ + pixel_delta_v_) * 0.5;
        double defocus_radius = focus_distance * 0.005236035605700127;
        defocus_disk_u_ = u * defocus_radius;
        defocus_disk_v_ = v * defocus_radius;
    }

    int width() const { return width_; }
    int height() const { return height_; }

    // Hashes the pixels in row-major order without storing the image.
    std::uint64_t render(const std::vector<Sphere>& world, Rng& rng) const {
        std::uint64_t checksum = 0xcbf29ce484222325;
        double scale = 1.0 / samples_per_pixel_;
        for (int row = 0; row < height_; ++row) {
            for (int column = 0; column < width_; ++column) {
                Vec3 color;
                for (int sample = 0; sample < samples_per_pixel_; ++sample) {
                    Ray ray = sample_ray(column, row, rng);
                    color += ray_color(ray, max_depth_, world, rng);
                }
                Vec3 rgb = color * scale;
                for (double channel : {rgb.x, rgb.y, rgb.z}) {
                    checksum = (checksum ^ to_byte(channel)) * 0x100000001b3;
                }
            }
        }
        return checksum;
    }

private:
    Ray sample_ray(int column, int row, Rng& rng) const {
        double dx = rng.next_double() - 0.5;
        double dy = rng.next_double() - 0.5;
        Vec3 sample = pixel00_ + pixel_delta_u_ * (column + dx) + pixel_delta_v_ * (row + dy);
        Vec3 p = random_in_unit_disk(rng);
        Vec3 origin = center_ + defocus_disk_u_ * p.x + defocus_disk_v_ * p.y;
        return {origin, sample - origin};
    }

    int width_;
    int height_;
    int samples_per_pixel_;
    int max_depth_;
    Vec3 center_{13.0, 2.0, 3.0};
    Vec3 pixel00_;
    Vec3 pixel_delta_u_;
    Vec3 pixel_delta_v_;
    Vec3 defocus_disk_u_;
    Vec3 defocus_disk_v_;
};

}  // namespace

int main() {
    Rng rng(42);
    std::vector<Sphere> world = random_scene(rng);
    Camera camera(200, 112, 4, 50);
    std::uint64_t checksum = camera.render(world, rng);
    std::cout << camera.width() << ' ' << camera.height() << ' ' << checksum << '\n';
}
