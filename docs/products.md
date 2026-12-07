# Products catalogue (`products.json`)

The Telecom panel can recognise your own products on a server and show each module's state: running, stopped or down. It also names the live SCTP/TCP links after the module that owns them and gives the AI Copilot notes about each product.

TermDeck ships no product data. To turn this on, create:

```
~/Library/Application Support/TermDeck/products.json
```

Start from the example, then restart TermDeck:

```bash
/Applications/TermDeck.app/Contents/MacOS/TermDeck --example-products > ~/Library/Application\ Support/TermDeck/products.json
```

The example is also in [`products.example.json`](products.example.json). Without the file, the Products section stays hidden and the server probe skips the product checks.

## Format

| Field | Meaning |
| --- | --- |
| `title` | Heading of the section, e.g. "Acme products". |
| `installRoots` | Folders your products are installed under, e.g. `["/opt/acme"]`. TermDeck lists folder names up to 4 levels down, and keeps only paths under these roots and `.jar` names from process arguments. |
| `stripImagePrefixes` | Image-name prefixes to ignore when matching, e.g. `"enterprise-"`. |
| `products[]` | `id`, `name`, `symbol` (an SF Symbol), `components[]`, optional `isInfra`, `markers`, `notes`. |
| `components[]` | `name`, plus any of `prefix`, `exact`, `units` (systemd, without `.service`), `ports`, `role` and `health` (a read-only command). |

A module counts as found when a folder, jar, Docker image, container name or systemd unit matches it. Its ports are only used once the product has been found some other way. Products marked `isInfra` (data stores, queues) only appear next to a real product.

Keep `notes` to things an operator would want the AI to know: file locations, units and health checks. Never put hostnames or credentials in this file.
