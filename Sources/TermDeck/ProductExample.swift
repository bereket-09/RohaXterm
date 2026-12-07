import Foundation

extension ProductCatalog {
    /// A made-up vendor ("Acme") with an SMSC, a Diameter router and their data stores.
    /// It shows the products.json format and drives the self-tests; it is never loaded as
    /// the user's catalogue. `TermDeck --example-products` prints it as JSON.
    static let example = ProductCatalog(
        title: "Acme products",
        installRoots: ["/opt/acme"],
        stripImagePrefixes: ["enterprise-"],
        products: [
            Product(id: "smsc", name: "SMSC", symbol: "message", components: [
                Component(name: "SMPP server", prefix: ["smpp-server"], ports: [2775],
                          role: "Accepts SMPP binds from applications and partners."),
                Component(name: "SMPP client", prefix: ["smpp-client"],
                          role: "Binds out to partner SMSCs over SMPP to deliver traffic."),
                Component(name: "SS7 module", prefix: ["ss7-gateway"],
                          role: "MAP over SIGTRAN towards the HLR and MSCs."),
                Component(name: "Routing", prefix: ["router"], ports: [9101],
                          role: "Chooses the route for every message."),
                Component(name: "Retries", prefix: ["retry-worker"], ports: [9102],
                          role: "Re-queues failed deliveries."),
                Component(name: "HTTP client", prefix: ["http-client"]),
                Component(name: "Orchestrator", prefix: ["orchestrator"]),
                Component(name: "Management backend", prefix: ["smsc-admin"], units: ["acme-smsc-admin"],
                          role: "Configuration API for the web console.",
                          health: "curl -s http://127.0.0.1:9100/health"),
                Component(name: "SMSC core", prefix: ["smsc-core"]),
            ], markers: ["smsc"],
            notes: "Acme SMSC (example). Modules run as containers (acme/enterprise-*) or from /opt/acme/<module>. SMPP on 2775."),
            Product(id: "dra", name: "DRA", symbol: "arrow.triangle.branch", components: [
                Component(name: "DRA core", prefix: ["dra-core"], exact: ["dra"], units: ["acme-dra"], ports: [3868],
                          role: "Routes Diameter between peers by realm and application.",
                          health: "systemctl status acme-dra --no-pager"),
                Component(name: "Management backend", prefix: ["dra-admin"], ports: [9200]),
                Component(name: "Management GUI", prefix: ["dra-gui"]),
            ], notes: "Acme DRA (example). systemd acme-dra.service, Diameter on 3868."),
            Product(id: "infra", name: "Data stores", symbol: "cylinder.split.1x2", components: [
                Component(name: "Redis", prefix: ["redis-cluster", "redis"], units: ["redis", "redis-server"], ports: [6379]),
                Component(name: "Kafka", prefix: ["kafka"], units: ["kafka"], ports: [9092]),
                Component(name: "Cassandra / Scylla", prefix: ["cassandra", "scylla"], units: ["cassandra", "scylla-server"], ports: [9042]),
                Component(name: "PostgreSQL", prefix: ["postgres", "postgresql"], units: ["postgresql"], ports: [5432]),
            ], isInfra: true),
        ])

    static var exampleJSON: String {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? e.encode(example)) ?? Data(), as: UTF8.self)
    }
}
