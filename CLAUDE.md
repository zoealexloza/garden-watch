# CLAUDE.md — Garden Watch (Plant Health Checker)

## What this project is

A portfolio project for a job application at **Roboflow** (a computer vision company; the role is Salesforce-adjacent). It shows a computer vision model integrated end-to-end into Salesforce.

**The story:** QR codes around a garden center say "Scan to report an unhealthy plant." Scanning opens a public Experience Cloud site where a visitor uploads a leaf photo. Salesforce sends the photo to a Roboflow Workflow, which returns a diagnosis. Salesforce saves the result, shows it to the visitor, and opens a Case for staff if the plant is unhealthy.

**Audience:** Roboflow hiring managers. Polish, clarity, and thoughtful design matter more than feature count. A finished, well-documented Phase 1 beats a half-built Phase 2.

## About the developer

- Experienced Salesforce developer: Apex, LWC, Flow, Experience Cloud (including guest-user sites and custom components), SSO.
- **New to computer vision.** Explain Roboflow and CV concepts when they come up. Salesforce concepts can be brief.

## Scope

### Phase 1 — Plant Health (build now)

1. Public Experience Cloud site (guest user, no login).
2. QR codes link to a report page with a location parameter, e.g. `/report?bed=tomato-row-3`. Store the `bed` value on the record.
3. LWC report page:
   - Photo tips shown to the user: "Photograph a single leaf against a plain background."
   - Client-side resize to ~512px before upload (the model only uses 224×224, and full phone photos can blow Apex heap limits).
   - Validate file type (JPEG/PNG/HEIC→convert if possible) and size before sending.
   - Show the result to the reporter immediately (e.g. "Looks like early blight. Staff have been notified." / healthy → thank-you, no Case).
4. Apex service: callout to the Roboflow Workflow via Named Credential, parse response, create `Plant_Diagnosis__c`, create Case when unhealthy.
5. Case routing:
   - `*_late_blight` → Case Priority **High**
   - `*_early_blight` → Case Priority **Medium**
   - `*_healthy` → **no Case**, record only
   - Confidence below threshold (start at 0.70, make it configurable via Custom Metadata) → route to **Expert Review** queue regardless of class.
6. Deliverables: clean GitHub repo, README with architecture diagram, setup steps, known limitations, and a ~2-minute demo video.

### Phase 2 — Spotted Lanternfly Sightings (DO NOT BUILD YET)

Design Phase 1 so this slots in later; do not implement it until asked.

- Second report type on the same site: pest sightings.
- Uses a Roboflow **object detection** model (not classification) — classes for SLF life stages: egg mass, early nymph, late nymph, adult; possibly look-alikes.
- `Pest_Sighting__c` with location (QR bed + optional browser geolocation), count, life stage.
- Staff map view of sightings (e.g. `lightning-map`).
- Button/link to also report to the Ohio Department of Agriculture (official reporting channel) — supplement official reporting, never replace it.
- Keep the report page, Apex service, and response parsing generic enough to support a second report type and a second Workflow.

## Roboflow side

- **Project type:** Classification
- **Dataset:** forked from Roboflow Universe (lab-style images: single leaf, plain gray background). Version v1: 11,284 images (9,292 train / 1,327 valid / 665 test). Augmentation: horizontal flip, ±15° rotation, ±15% brightness, 2 outputs per example.
- **Classes (exact strings the API returns — use these in code):**
  - `potato_early_blight`
  - `potato_healthy`
  - `potato_late_blight`
  - `tomato_early_blight`
  - `tomato_healthy`
  - `tomato_late_blight`
- The model can also return a leftover "placeholder" class from the source dataset. Treat it, and any unrecognized class, as unknown → route to Expert Review.
- potato_healthy has very few training/test images; its accuracy is less reliable. Note in README known limitations.
- **Model:** ConvNeXt-Tiny, input resized (stretch) to 224×224.
- **Model ID:** `zoeloza/plant-leaf-disease-classificatio-rqi6y-hkw07-1-convnext_tiny-t1` (test set precision 99.7%, recall 99.8%; known confusion: tomato_late_blight occasionally predicted as tomato_early_blight).
- **Workflow:** "Custom Workflow" (slug `custom-workflow`) — image in → classification model (confidence threshold 0.1) → one output named `model_output`. Published and live. Runtime: Serverless Cloud API. **Care tips are NOT in the Workflow** — they live in Salesforce Custom Metadata so staff can edit them.
- **Endpoint:** `POST https://serverless.roboflow.com/infer/workflows/zoeloza/custom-workflow`
- **Request body:**
  ```json
  { "api_key": "<from Named Credential>", "inputs": { "image": { "type": "base64", "value": "<base64 image>" } } }
  ```
- **Real sample response** (tested on a validation image):
  ```json
  {
    "outputs": [
      {
        "model_output": {
          "inference_id": "2b864118-ee94-43ab-8878-3043d5c08eef",
          "time": 0.0114,
          "image": { "width": 256, "height": 256 },
          "predictions": [
            { "class": "tomato_early_blight", "class_id": 0, "confidence": 1.0 }
          ],
          "top": "tomato_early_blight",
          "confidence": 1.0,
          "prediction_type": "classification",
          "parent_id": "image",
          "root_parent_id": "image"
        }
      }
    ]
  }
  ```
- **Parsing rules:** read `outputs[0].model_output.top` and `outputs[0].model_output.confidence`. The inner `predictions` array only lists classes above the 0.1 threshold, so it can have one or several entries — don't rely on its length. Ignore unknown extra fields (e.g. `resolved_model`) so the parser doesn't break if Roboflow adds fields.

### Roboflow limits

- Workflow runtime on the Serverless Cloud API is capped at **20 seconds** per request. Keep the Workflow simple.
- **Credits are very limited** (free plan, ~4 credits left after the first training run). **Never start a training run, generate versions, or run batch jobs without asking first.** Single test inferences are cheap (~0.0625 credits per 1k images) and are fine.
- Free-plan projects are public on Roboflow Universe — never put secrets or private data in the Roboflow project.

## Salesforce components

- `Plant_Diagnosis__c` — fields: Image (file link or ContentDocument reference), Diagnosis (class string), Plant (Tomato/Potato), Condition (Healthy/Early Blight/Late Blight), Confidence (percent), Care Tip (long text), Bed/Location (text, from QR param), Related Case (lookup), Status.
- Named Credential + External Credential for the Roboflow API key.
- Apex service class for the callout, plus a response wrapper class.
- Custom Metadata for config: confidence threshold, class → priority mapping, class → display text.
- LWC for upload + results, exposed to Experience Cloud.
- Flow or Apex for Case creation and routing to the Expert Review queue.
- Permission set for the site guest user.

## Rules and constraints

### Security
- **Never hardcode or commit the Roboflow API key** or any credential. It lives only in the External Credential in the org. Add anything sensitive to `.gitignore` / `.forceignore`.
- The repo will be public. Don't commit org IDs, usernames, or real personal data.
- Guest user access must be minimal: grant only what the report page needs. The guest user permission set needs access to the External Credential principal, or the callout will fail.
- Guest users can't own records and have strict sharing limits — handle record/Case creation in Apex with deliberate sharing choices, and comment why.
- Abuse protection: file size and type checks, plus simple rate limiting.

### Apex
- **No callouts after DML in the same transaction** (uncommitted work pending). Do the callout first, or use a Queueable with `Database.AllowsCallouts`.
- Watch heap limits (6 MB sync / 12 MB async). Base64 images grow ~33% — resize client-side.
- Bulkify everything; no SOQL/DML in loops.
- Handle callout failures gracefully: timeouts, non-200 responses, malformed JSON, unknown class strings. The visitor should always see a friendly message, and failures should be logged.
- Tests: use `HttpCalloutMock`; cover success, each class, low confidence, and error paths. Aim for 90%+ coverage, not just the 75% minimum.
- Use the `sourceApiVersion` from `sfdx-project.json` for all metadata.

### Workflow for Claude
- Deploy only to the Developer Edition / scratch org — there is no production org.
- Don't build Phase 2 features until asked.
- Ask before adding new managed packages or third-party dependencies.
- Keep code readable and well commented — this is a portfolio piece people will read.
- Keep the README current as features land.

## Known limitations (document in README)

- Training data is lab-style (single leaf, plain background). The model will do worse on cluttered garden photos — hence the photo tips in the UI. Future work: collect real garden photos and retrain.
- Only tomato and potato, and only early blight, late blight, and healthy. Future work: more crops and conditions.
- The model occasionally mistakes tomato late blight for early blight — the riskier direction, since late blight is the urgent one. Mitigated by always opening a Case for any blight and routing low-confidence results to Expert Review.
- Single model architecture so far. Future work: compare ConvNeXt-Tiny with ViT-Base.