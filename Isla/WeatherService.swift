import AppKit
import CoreLocation
import SwiftUI

/// Current conditions from Open-Meteo (no account or key needed), for either the Mac's
/// location or a city typed into Settings.
final class WeatherService: NSObject, ObservableObject, CLLocationManagerDelegate {
    /// Opens Apple's Weather app.
    func openWeatherApp() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.weather") else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
    }

    struct Reading {
        var temperature: Double
        var feelsLike: Double
        var high: Double?
        var low: Double?
        var rainChance: Int?
        var code: Int
        var isDay: Bool
        var place: String

        var symbol: String {
            switch code {
            case 0: return isDay ? "sun.max.fill" : "moon.stars.fill"
            case 1, 2: return isDay ? "cloud.sun.fill" : "cloud.moon.fill"
            case 3: return "cloud.fill"
            case 45, 48: return "cloud.fog.fill"
            case 51...57: return "cloud.drizzle.fill"
            case 65, 67, 82: return "cloud.heavyrain.fill"
            case 61...66, 80, 81: return "cloud.rain.fill"
            case 71...77, 85, 86: return "cloud.snow.fill"
            case 95...99: return "cloud.bolt.rain.fill"
            default: return "cloud.fill"
            }
        }

        var summary: String {
            switch code {
            case 0: return "Clear"
            case 1: return "Mostly clear"
            case 2: return "Partly cloudy"
            case 3: return "Overcast"
            case 45, 48: return "Fog"
            case 51...55: return "Drizzle"
            case 56, 57: return "Freezing drizzle"
            case 61, 80: return "Light rain"
            case 63, 81: return "Rain"
            case 65, 82: return "Heavy rain"
            case 66, 67: return "Freezing rain"
            case 71, 85: return "Light snow"
            case 73: return "Snow"
            case 75, 86: return "Heavy snow"
            case 77: return "Snow grains"
            case 95: return "Thunderstorm"
            case 96, 99: return "Thunderstorm, hail"
            default: return "Cloudy"
            }
        }
    }

    enum Status {
        case loading
        case ready
        case needsLocation
        case cityNotFound
        case offline
    }

    @Published private(set) var reading: Reading?
    @Published private(set) var status: Status = .loading

    private let manager = CLLocationManager()
    private let geocoder = CLGeocoder()
    private var lastFetch: Date?
    private var timer: Timer?
    private var generation = 0

    private var cityOverride: String {
        (UserDefaults.standard.string(forKey: Prefs.weatherCity) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func start() {
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyKilometer
        refresh(force: true)
        let t = Timer(timeInterval: 900, repeats: true) { [weak self] _ in self?.refresh(force: true) }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Reloads if the last reading is older than ten minutes, or always when forced.
    func refresh(force: Bool = false) {
        if !force, let lastFetch, Date().timeIntervalSince(lastFetch) < 600 { return }
        generation += 1
        let city = cityOverride
        if !city.isEmpty {
            lookUp(city: city, generation: generation)
            return
        }
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            reading = nil
            status = .needsLocation
        default:
            manager.requestLocation()
        }
    }

    // MARK: Location

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard cityOverride.isEmpty else { return }
        switch manager.authorizationStatus {
        case .notDetermined:
            break
        case .denied, .restricted:
            reading = nil
            status = .needsLocation
        default:
            manager.requestLocation()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard cityOverride.isEmpty, let location = locations.last else { return }
        let current = generation
        Diagnostics.note("weather: got a location fix")
        geocoder.cancelGeocode()
        geocoder.reverseGeocodeLocation(location) { [weak self] placemarks, _ in
            let place = placemarks?.first?.locality ?? placemarks?.first?.administrativeArea ?? ""
            DispatchQueue.main.async {
                self?.fetch(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude,
                            place: place, generation: current)
            }
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Diagnostics.note("weather: location failed: \(error.localizedDescription)")
        guard cityOverride.isEmpty, reading == nil else { return }
        if (error as? CLError)?.code == .denied {
            status = .needsLocation
        } else {
            status = .offline
        }
    }

    // MARK: Network

    private func lookUp(city: String, generation current: Int) {
        var components = URLComponents(string: "https://geocoding-api.open-meteo.com/v1/search")
        components?.queryItems = [
            URLQueryItem(name: "name", value: city),
            URLQueryItem(name: "count", value: "1"),
            URLQueryItem(name: "language", value: "en"),
            URLQueryItem(name: "format", value: "json"),
        ]
        guard let url = components?.url else { return }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            let object = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            let first = (object?["results"] as? [[String: Any]])?.first
            let latitude = (first?["latitude"] as? NSNumber)?.doubleValue
            let longitude = (first?["longitude"] as? NSNumber)?.doubleValue
            let name = first?["name"] as? String
            DispatchQueue.main.async {
                guard let self, self.generation == current else { return }
                if let latitude, let longitude {
                    self.fetch(latitude: latitude, longitude: longitude, place: name ?? city, generation: current)
                } else {
                    self.reading = nil
                    self.status = data == nil ? .offline : .cityNotFound
                }
            }
        }.resume()
    }

    private func fetch(latitude: Double, longitude: Double, place: String, generation current: Int) {
        guard generation == current else { return }
        var components = URLComponents(string: "https://api.open-meteo.com/v1/forecast")
        components?.queryItems = [
            URLQueryItem(name: "latitude", value: String(format: "%.3f", latitude)),
            URLQueryItem(name: "longitude", value: String(format: "%.3f", longitude)),
            URLQueryItem(name: "current", value: "temperature_2m,apparent_temperature,weather_code,is_day"),
            URLQueryItem(name: "daily", value: "temperature_2m_max,temperature_2m_min,precipitation_probability_max"),
            URLQueryItem(name: "forecast_days", value: "1"),
            URLQueryItem(name: "timezone", value: "auto"),
            URLQueryItem(name: "temperature_unit", value: Prefs.bool(Prefs.weatherFahrenheit) ? "fahrenheit" : "celsius"),
        ]
        guard let url = components?.url else { return }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, error in
            func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }
            let object = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            let now = object?["current"] as? [String: Any]
            let daily = object?["daily"] as? [String: Any]
            var result: Reading?
            if let temperature = number(now?["temperature_2m"]) {
                result = Reading(
                    temperature: temperature,
                    feelsLike: number(now?["apparent_temperature"]) ?? temperature,
                    high: number((daily?["temperature_2m_max"] as? [Any])?.first),
                    low: number((daily?["temperature_2m_min"] as? [Any])?.first),
                    rainChance: number((daily?["precipitation_probability_max"] as? [Any])?.first).map { Int($0) },
                    code: Int(number(now?["weather_code"]) ?? 3),
                    isDay: (number(now?["is_day"]) ?? 1) != 0,
                    place: place)
            }
            DispatchQueue.main.async {
                guard let self, self.generation == current else { return }
                if let result {
                    self.reading = result
                    self.status = .ready
                    self.lastFetch = Date()
                    Diagnostics.note("weather: \(Int(result.temperature.rounded()))° code \(result.code) in '\(result.place)'")
                } else {
                    Diagnostics.note("weather: fetch failed \(error?.localizedDescription ?? "bad response")")
                    if self.reading == nil { self.status = .offline }
                }
            }
        }.resume()
    }
}
