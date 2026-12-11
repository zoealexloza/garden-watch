# Garden Watch: Plant Health Checker

QR codes around a garden center say **"Scan to report an unhealthy plant."** Scanning opens a public Salesforce Experience Cloud page, where the visitor takes a photo of a leaf. Salesforce sends the photo to a computer vision model on [Roboflow](https://roboflow.com) and shows the visitor the diagnosis straight away. It also saves the report and opens a Case for staff when the plant looks sick.

**Demo video (2 minutes):**

[![Garden Watch demo video](https://img.youtube.com/vi/IL7Ie5J9aUk/maxresdefault.jpg)](https://youtu.be/IL7Ie5J9aUk)

## How it works

### Architecture

```mermaid
flowchart LR
    subgraph Phone["Visitor's phone · no login"]
        LWC["Scan QR code<br/>/report?bed=tomato-row-3<br/><br/>gardenWatchReport LWC<br/>photo tips · resize to 512 px"]
    end

    subgraph SF["Salesforce org"]
        CTRL["PlantReportController<br/>Experience Cloud site<br/>runs as guest user"]
        SVC["PlantDiagnosisService<br/>validate · rate limit<br/>care tip from Custom Metadata"]
        CLIENT["RoboflowClient<br/>API key from<br/>Named Credential"]
        REC[("Plant_Diagnosis__c<br/>+ leaf photo")]
        FLOW["Case routing Flow<br/>priority and queue<br/>from Custom Metadata"]
        CASE(["Case for staff<br/>in the Garden Watch app"])
    end

    subgraph RF["Roboflow Serverless API"]
        WF["Workflow → ConvNeXt-Tiny<br/>classifier, 6 classes"]
    end

    LWC <-- "photo + bed<br/>diagnosis + care tip" --> CTRL
    CTRL --> SVC
    SVC --> CLIENT
    CLIENT <-- "image<br/>top class + confidence" --> WF
    SVC -- "save" --> REC
    REC --> FLOW
    FLOW -- "if blight or<br/>low confidence" --> CASE
```

The API key never leaves Salesforce's credential store: Apex sends a merge field, and the platform swaps in the key as the request leaves the org. The guest user has no object permissions at all; the service saves records in system mode (see [PlantDiagnosisService](force-app/main/default/classes/PlantDiagnosisService.cls) for why).

### Request flow

```
QR code  ─►  /report?bed=tomato-row-3  (Experience Cloud, guest user)
                │  gardenWatchReport LWC: photo tips, resize to 512 px JPEG, 30 s cooldown
                ▼
PlantReportController.submitReport()      turns the outcome into a visitor-friendly result
                ▼
PlantDiagnosisService.submit()            Apex, synchronous
                │  1. validate: JPEG/PNG by content, ≤ 1 MB, clean bed id, hourly cap
                │  2. callout ──► Roboflow Workflow ──► top class + confidence
                │  3. look up plant, condition and care tip in Diagnosis_Class__mdt
                │  4. save Plant_Diagnosis__c and attach the photo (always, even if step 2 failed)
                │       └─ record-triggered Flow opens and routes a Case
                ▼
Visitor sees the result         Staff work the Case from their queue
```

**Callout before DML.** Apex does not allow a callout once a transaction has unsaved changes, so the service calls Roboflow first and saves everything afterwards. Because the call is synchronous, the visitor gets an answer in a single request.

**Case routing** is a record-triggered Flow (*Plant Diagnosis Case Routing*). Its rules come from custom metadata, so changing a priority or the threshold needs no edit to the Flow or the code:

| Model result | Case |
| --- | --- |
| Confidence below threshold (70%), unrecognised class, or callout failure | **Expert Review** queue whatever the class. Keeps the class priority, or Medium if there is none |
| `*_late_blight` | **Plant Care Team** queue, priority High |
| `*_early_blight` | **Plant Care Team** queue, priority Medium |
| `*_healthy` | No Case, record only |

**Repeat reports for the same bed share one Case.** Several visitors may photograph the same sick plant. Before opening a Case, the Flow looks for an open Case for the same bed (`Case.Garden_Bed__c`). If there is one, the new report joins it instead:

- The diagnosis is linked to that Case and marked `Repeat_Report__c`. Staff see every photo for the bed in the Case's *Plant Diagnoses* list.
- A confident result that is more urgent raises the Case's priority (early blight's Medium becomes High when late blight is reported) and retitles the Case after it, so the subject always names the most urgent finding. Uncertain results never change the priority or subject, and priority is never lowered.
- The Case's *Number of Reports* goes up by one and *Last Reported* is stamped with the time. Both show in the Case's highlights panel and as columns in the two queue list views, so a bed that keeps being reported stands out, and a recent *Last Reported* shows the problem is still active.
- An internal Case comment records each extra report, e.g. *"Another report for this bed: PD-00023, Tomato Late Blight at 100%. Priority raised to High. This Case now has 2 reports."*
- The visitor still sees their result, with *"Our plant team already knows about a problem here and will check it soon."*

Closed Cases are not reused, so blight that comes back after staff close a Case opens a new one. Reports without a bed can't be grouped and always open their own Case.

**Why Flow for routing and Apex for the integration.** The callout, parsing and guest-user security are the hard, stable parts, and they need tests, so they live in Apex. Routing (queues, priorities, notifications) changes as the business changes, so it lives where an admin can maintain it. If routing fails (for example, someone adds a required field to Case), the Flow writes the error to the diagnosis instead of rolling back the save, so the visitor's report is never lost.

## Components

| Component | Purpose |
| --- | --- |
| `Plant_Diagnosis__c` | One report: class, plant, condition, confidence, care tip, bed, status and the raw response. The photo is attached as a File on this record only: the site guest user can't share a File with a second record, so the Case's description names the diagnosis that holds the photo. `Needs_Expert_Review__c` is a formula covering the review cases in the table above. `Repeat_Report__c` marks a report that joined a Case already open for its bed. |
| `Case.Garden_Bed__c` | The bed a Case is about, copied from its first report. The routing Flow matches repeat reports on it. |
| `Case.Report_Count__c`, `Case.Last_Reported__c` | *Number of Reports* and *Last Reported*. Kept by the routing Flow (a roll-up summary isn't possible because Plant Diagnosis uses a lookup to Case). The *Garden Watch Case* compact layout puts them in the highlights panel. |
| `Diagnosis_Class__mdt` | One record per model class, named with the exact class string (e.g. `tomato_late_blight`). Holds the plant, condition, Case priority, care tip and message for the visitor. Care tips live here rather than in the Roboflow workflow so staff can edit them without touching the model. |
| `Roboflow_Workflow__mdt` | One record per Roboflow Workflow: workspace, workflow id, confidence threshold and an hourly request cap. A second workflow (e.g. pest sightings) needs only a new record. |
| `Roboflow` External Credential and Named Credential | Holds the API key. Apex sends the merge field `{!$Credential.Roboflow.ApiKey}`, and Salesforce fills in the key only as the request leaves the org. |
| `RoboflowClient` | Makes the HTTP call and parses the response. No DML. |
| `PlantDiagnosisService` | Validates the input, applies the hourly cap, makes the callout, saves the report. Runs `without sharing` on purpose; the class comment explains why. |
| `PlantReportController` | Apex behind the report page. Returns a short result (diagnosed, needs review, or failed) and never shows internal errors to visitors. |
| `gardenWatchReport` LWC | The report page. Reads the bed from `?bed=`, shows photo tips, resizes the photo in the browser (which also converts HEIC and strips GPS data), and shows the result with the model's confidence. |
| *Plant Diagnosis Case Routing* Flow | Opens and routes a Case when a new diagnosis needs attention, or adds the diagnosis to the Case already open for its bed, then links them. The Case description names that diagnosis (e.g. PD-00010) and says the leaf photo is attached there. |
| *Plant Care Team* and *Expert Review* queues | Case queues for confident blight results and for results a person needs to check. |
| `Plant_Health_Guest` permission set | Site guest user. Grants only the Roboflow credential, the report page controller, and Read on User External Credential (Salesforce requires it for any user who calls out through an External Credential). No access to any business object. |
| `Plant_Health_Staff` permission set | Read access to reports, the Garden Watch app and the Plant Diagnoses tab, plus the Roboflow credential so staff can test a diagnosis from inside the org. |
| *Garden Watch* Lightning app | Where staff work: Cases, Plant Diagnoses, Reports and Dashboards. Plant Diagnosis list views (*Needs Expert Review*, *Failed Checks*, *Last 7 Days*) and the two queue list views on Cases (with Garden Bed, Priority, Number of Reports and Last Reported columns) are the starting points. |
| Page layouts | The Plant Diagnosis layout groups the result, location and linked Case, shows the care tip the visitor saw, and keeps the raw response and any error in a *Troubleshooting* section. The Case layout puts the *Plant Diagnoses* related list first, so the report and its photo are one click from the Case, and drops the Files and Notes & Attachments lists (photos are never stored on the Case). |
| *Garden Watch* site | Public Experience Cloud site (Build Your Own LWR template) with guest access. Both the home page and `/report` hold the report component; QR codes link to `/report?bed=<bed-name>`. |

## Setup

1. **Turn on Digital Experiences**: `sf project deploy start -d force-app/main/default/settings -o <your-org>`. This can't be turned off again in that org.
2. **Create the site** so it exists before its pages are deployed: `sf community create --name "Garden Watch" --template-name "Build Your Own (LWR)" --url-path-prefix gardenwatch -o <your-org>`. Site creation runs in the background and takes a minute or two.
3. **Deploy everything else**: `sf project deploy start -d force-app -o <your-org>`
4. **Add the API key** (this step is manual, so the key stays out of source control). In Setup > Named Credentials > External Credentials > **Roboflow**, find the **RoboflowPrincipal** principal and add an authentication parameter named `ApiKey` with your Roboflow API key.
5. **Point it at your workflow** (only if you use your own Roboflow workflow). The **Plant Health** record of Roboflow Workflow custom metadata holds the workspace and workflow id from the workflow URL, `https://serverless.roboflow.com/infer/workflows/<workspace>/<workflow-id>`.
6. Assign **Plant Health Guest** to the site's guest user (the user named "Garden Watch Site Guest User"; its Id is `GuestUserId` on the site's `Site` record) and **Plant Health Staff** to staff.
7. **Take the site live**: in Setup > Digital Experiences > All Sites, activate Garden Watch, then run `sf community publish --name "Garden Watch" -o <your-org>`. The site's Network metadata isn't in this repo because it holds the admin's email address.
8. Add staff to the **Plant Care Team** and **Expert Review** queues (Setup > Queues).

## The model

- **Task:** image classification. The model assigns one label to the whole photo.
- **Classes:** `tomato_` and `potato_` combined with `early_blight`, `late_blight` or `healthy` (6 in all).
- **Data:** forked from Roboflow Universe. 11,284 images (9,292 train, 1,327 validation, 665 test), augmented with flips, ±15° rotation and ±15% brightness.
- **Architecture:** ConvNeXt-Tiny. Input is resized to 224×224.
- **Serving:** a Roboflow Workflow (image → classification model → one output, `model_output`) on the Serverless API. Salesforce reads `model_output.top` (the most likely class) and `model_output.confidence` (0 to 1).

**What "confidence" means.** A classification model scores every class and reports the highest one as `top`. Confidence is that score, not a guaranteed accuracy, so the app treats anything under 70% as a question for a person rather than an answer.

### Evaluation

These are Roboflow Model Evaluation results on the **665-image test split**, which the model never saw during training. Median inference time during evaluation was 3.7 ms per image.

| Class | Test images | Precision | Recall | F1 |
| --- | ---: | ---: | ---: | ---: |
| `potato_early_blight` | 102 | 1.000 | 1.000 | 1.000 |
| `potato_healthy` | 11 | 1.000 | 1.000 | 1.000 |
| `potato_late_blight` | 94 | 1.000 | 1.000 | 1.000 |
| `tomato_early_blight` | 112 | 0.991 | 1.000 | 0.996 |
| `tomato_healthy` | 151 | 1.000 | 1.000 | 1.000 |
| `tomato_late_blight` | 195 | 1.000 | 0.990 | 0.995 |
| **Overall** | **665** | **0.997** | **0.998** | **0.998** |

*Precision* asks "when the model says X, how often is it right?" *Recall* asks "of the real X leaves, how many did it find?" F1 combines the two.

The **confusion matrix** shows which classes get mixed up. At Roboflow's default 20% threshold there are only two errors, and both are the known weak spot: two `tomato_late_blight` leaves labelled `tomato_early_blight`.

At the app's **70% threshold**, here is what would happen to the 665 test images:

- **662** get the correct label with enough confidence to act on.
- **2** score under 70% (one potato late blight, one tomato late blight). They go to **Expert Review**.
- **1** tomato late blight leaf is confidently labelled early blight. It still opens a Case, but at Medium priority instead of High.

So no diseased test leaf would have gone without a Case. The one remaining risk is a late blight leaf being triaged as less urgent than it is.

**Read these numbers with care.** The test images come from the same lab-style collection as the training images, so they say little about phone photos taken in a garden (see Known limitations). `potato_healthy` has only 11 test images, too few for a reliable score.

## Tests

```
sf apex run test -n RoboflowClientTest -n PlantDiagnosisServiceTest -n PlantReportControllerTest -o <your-org> -r human -c
npm install && npm run test:unit   # LWC Jest tests
```

The tests use `RoboflowHttpMock` in place of the real API. They run as a user who holds only the guest permission set, which shows the service works with the guest user's minimal access. The routing Flow runs during these tests too, so every route in the table above is checked end to end.

## Known limitations

- **Lab-style training data.** The training photos show a single leaf on a plain background, so the model will do worse on cluttered garden photos. The report page asks visitors to photograph one leaf against a plain background. Future work: collect real garden photos and retrain.
- **Narrow coverage.** Only tomato and potato, and only early blight, late blight and healthy. Anything else comes back as one of these six labels, usually with lower confidence, which is one reason low-confidence results go to a person.
- **Late blight is sometimes called early blight.** On the test split this happened to 2 of 195 late blight leaves, the only errors the model made. That is the riskier mistake, since late blight is the urgent one. It is mitigated by opening a Case for any blight result, and by sending low-confidence results to Expert Review.
- **Site-wide rate limit.** Every visitor shares the one guest user, so the server cap (10 reports an hour, set low to protect the free-plan Roboflow credits and the Developer Edition storage) applies to everyone at once. A flood of reports would block real visitors for up to an hour. The per-browser cooldown is easy to get around. That is acceptable for a demo; a real deployment would add a CAPTCHA or per-IP limiting at the edge.
- **Grouping is by bed, not by plant.** A bed such as *Tomato Row 3* holds many plants, so two different sick plants in one row share a Case. That matches how staff work (they check the whole row), but a Case can describe more than one problem. Repeat reports also still use Roboflow credits, since each photo is diagnosed. Two reports for the same bed in the same instant could each open a Case; the next report joins the older one.
- **`potato_healthy` is under-represented.** It has only 11 test images (out of 665), so its perfect test score is much less reliable than the other classes'.
- **Leftover `placeholder` class.** The source dataset includes a `placeholder` class that the model can still return. It has no `Diagnosis_Class__mdt` record, so it is treated like any unrecognised class and goes to Expert Review.
- **One architecture so far.** Future work: compare ConvNeXt-Tiny with ViT-Base.
