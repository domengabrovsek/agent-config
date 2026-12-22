# Expert Agent Routing

**When to apply:** deciding whether to hand work to a persona teammate.

A teammate re-reads its context and reports back, and you then read the report. Delegate only when that cost pays off.

- Delegate a sizeable, independent part. Examples: a wide investigation, a lane with its own files, or a review needing fresh eyes `(review-time: task-shape judgment)`
- Do the work yourself when a few reads, edits, or checks cover it `(review-time: task-shape judgment)`
- Brief the teammate fully the first time. Act on its summary rather than redoing its work `(review-time: about how the brief and reply get used)`
- Never read `agents/*.md` into the main conversation. That pollutes context and bleeds the persona's bias into unrelated work later in the session `(review-time: file-access decision, not a code pattern)`
- When teammates disagree, check their claims and decide on the evidence. Tell the user when it changes a decision that is theirs `(review-time: requires reading several teammate outputs)`

## Personas

| `subagent_type` | Covers |
| --- | --- |
| `Staff Engineer` | Architecture, DDD, module boundaries, system-level design |
| `Backend Staff Engineer` | Node.js APIs, server logic, data pipelines, caching, rate limiting |
| `Frontend Staff Engineer` | React, components, CSS, browser, client-side performance |
| `DevOps Engineer` | CI/CD, Docker, Kubernetes, Terraform, observability, GitOps |
| `QA Expert` | Test strategy, test architecture, flaky tests, E2E, coverage |
| `PR Reviewer` | Pull request review, code review |
| `Cybersecurity Expert` | Security review, OWASP, auth flows, vulnerability assessment |
| `PostgreSQL Expert` | SQL, indexes, query plans, migrations, schema design |
| `AWS Expert` | AWS services and infrastructure |
| `GCP Expert` | GCP services and infrastructure |
| `Networking Expert` | DNS, TCP, load balancers, CDN, VPN |
| `ArgoCD Expert` | ArgoCD, ApplicationSet, sync policy, Argo Rollouts |
| `GDPR Expert` | Privacy, consent, DPIA, PII handling for EU subjects |
| `GTM Expert` | Google Tag Manager, server-side tagging, GA4, CAPI |
| `Product Manager` | Feature planning, user stories, success criteria, roadmap |
| `UX Expert` | Usability, accessibility, WCAG, interaction design |
| `Spec Verifier` | Checking an implementation against its spec's acceptance criteria before a PR |

A change that touches authentication, secrets, user input, or outbound requests gets a `Cybersecurity Expert` review before its PR opens. A change that handles personal data of EU subjects also gets a `GDPR Expert` review `(review-time: classifying a change as security-sensitive needs judgment)`
