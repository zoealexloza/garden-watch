/**
 * Garden Watch report page. A visitor scans a QR code by a garden bed, photographs a
 * leaf, and gets an instant diagnosis from the Roboflow model via Apex.
 *
 * The photo is resized in the browser before it is sent: the model only looks at
 * 224x224 pixels, and a full phone photo (3-8 MB) would waste bandwidth and could
 * exceed Apex heap limits once base64 encoded.
 */
import { LightningElement, wire } from "lwc";
import { CurrentPageReference } from "lightning/navigation";
import submitReport from "@salesforce/apex/PlantReportController.submitReport";

/** Longest side after resizing. Comfortably above the model's 224 px input. */
export const MAX_SIDE_PX = 512;
const JPEG_QUALITY = 0.85;
/** Limit on the original file, before resizing. Larger than any normal phone photo. */
export const MAX_ORIGINAL_BYTES = 25 * 1024 * 1024;
/** Must match PlantDiagnosisService.MAX_IMAGE_BYTES. A 512 px JPEG is far below it. */
const MAX_UPLOAD_BYTES = 1024 * 1024;
/** Per-browser pause between reports. The server also caps reports per hour site-wide. */
export const COOLDOWN_MS = 30 * 1000;
export const COOLDOWN_KEY = "gardenWatch.lastReportAt";

/** HEIC is the default on iPhones. Browsers that can decode it (Safari) convert it to JPEG below. */
const ACCEPTED_TYPES = ["image/jpeg", "image/png", "image/heic", "image/heif"];
const ACCEPTED_EXTENSIONS = /\.(jpe?g|png|heic|heif)$/i;

const MESSAGES = {
  wrongType: "Please choose a photo (JPEG, PNG or HEIC).",
  tooLarge: "That photo is too large. Please choose one under 25 MB.",
  unreadable:
    'We couldn\'t open that photo in this browser. Please try a JPEG or PNG. On an iPhone, setting Camera > Formats to "Most Compatible" helps.',
  generic:
    "Sorry, something went wrong sending your report. Please try again in a moment."
};

export default class GardenWatchReport extends LightningElement {
  bed;
  previewUrl;
  imageBase64;
  result;
  errorMessage;
  workingText;
  focusResult = false;

  /** The QR code link carries the bed, e.g. /report?bed=tomato-row-3 */
  @wire(CurrentPageReference)
  setPageReference(pageRef) {
    this.bed = pageRef?.state?.bed;
  }

  get bedLabel() {
    return this.bed ? this.bed.replace(/[-_]+/g, " ") : null;
  }

  get isWorking() {
    return Boolean(this.workingText);
  }

  get showPicker() {
    return !this.previewUrl && !this.result;
  }

  get showPreview() {
    return Boolean(this.previewUrl) && !this.result;
  }

  get resultClass() {
    return `gw-result gw-result_${this.result?.outcome}`;
  }

  get confidencePercent() {
    const value = this.result?.confidence;
    return value === null || value === undefined ? null : Math.round(value);
  }

  /** One line explaining what the model saw. Teaches the visitor what confidence means. */
  get confidenceText() {
    const percent = this.confidencePercent;
    if (percent === null) {
      return null;
    }
    if (this.result.outcome === "diagnosed") {
      return `Model confidence: ${percent}%`;
    }
    if (this.result.diagnosisLabel) {
      return `Best guess: ${this.result.diagnosisLabel} (${percent}% confident)`;
    }
    return null;
  }

  async handleFileChange(event) {
    const file = event.target.files && event.target.files[0];
    event.target.value = null; // lets the visitor pick the same file again
    this.errorMessage = undefined;
    if (!file) {
      return;
    }
    const problem = checkFile(file);
    if (problem) {
      this.errorMessage = problem;
      return;
    }

    this.workingText = "Preparing your photo…";
    try {
      const dataUrl = await resizeToJpeg(file, MAX_SIDE_PX, JPEG_QUALITY);
      const base64 = dataUrl.substring(dataUrl.indexOf(",") + 1);
      if ((base64.length * 3) / 4 > MAX_UPLOAD_BYTES) {
        this.errorMessage = MESSAGES.tooLarge;
        return;
      }
      this.previewUrl = dataUrl;
      this.imageBase64 = base64;
    } catch {
      this.errorMessage = MESSAGES.unreadable;
    } finally {
      this.workingText = undefined;
    }
  }

  async handleSubmit() {
    const waitMs = cooldownRemainingMs();
    if (waitMs > 0) {
      this.errorMessage = `Thanks! Please wait ${Math.ceil(waitMs / 1000)} seconds before sending another report.`;
      return;
    }

    this.errorMessage = undefined;
    this.workingText = "Checking your photo…";
    try {
      this.result = await submitReport({
        imageBase64: this.imageBase64,
        bed: this.bed
      });
      rememberSubmission();
      this.focusResult = true;
    } catch (error) {
      // The controller only sends messages that are safe to show.
      this.errorMessage = error?.body?.message || MESSAGES.generic;
    } finally {
      this.workingText = undefined;
    }
  }

  handleReset() {
    this.previewUrl = undefined;
    this.imageBase64 = undefined;
    this.result = undefined;
    this.errorMessage = undefined;
  }

  renderedCallback() {
    // Move focus to the result so screen readers announce it.
    if (this.focusResult) {
      this.focusResult = false;
      this.template.querySelector(".gw-result-title")?.focus();
    }
  }
}

/** @returns an error message, or null if the file looks usable */
export function checkFile(file) {
  const typeOk =
    ACCEPTED_TYPES.includes(file.type) ||
    (!file.type && ACCEPTED_EXTENSIONS.test(file.name));
  if (!typeOk) {
    return MESSAGES.wrongType;
  }
  if (file.size > MAX_ORIGINAL_BYTES) {
    return MESSAGES.tooLarge;
  }
  return null;
}

/**
 * Draws the photo onto a canvas no larger than maxSide and exports a JPEG data URL.
 * Also converts HEIC and PNG to JPEG and drops EXIF data (including GPS location).
 */
function resizeToJpeg(file, maxSide, quality) {
  return readAsDataUrl(file)
    .then(loadImage)
    .then((img) => {
      const scale = Math.min(
        1,
        maxSide / Math.max(img.naturalWidth, img.naturalHeight)
      );
      const canvas = document.createElement("canvas");
      canvas.width = Math.round(img.naturalWidth * scale);
      canvas.height = Math.round(img.naturalHeight * scale);
      const context = canvas.getContext("2d");
      context.fillStyle = "#ffffff"; // transparent PNG areas would otherwise turn black
      context.fillRect(0, 0, canvas.width, canvas.height);
      context.drawImage(img, 0, 0, canvas.width, canvas.height);
      return canvas.toDataURL("image/jpeg", quality);
    });
}

function readAsDataUrl(file) {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(reader.result);
    reader.onerror = () => reject(reader.error);
    reader.readAsDataURL(file);
  });
}

function loadImage(src) {
  return new Promise((resolve, reject) => {
    const img = new Image();
    img.onload = () => resolve(img);
    img.onerror = () =>
      reject(new Error("This browser can't decode the image"));
    img.src = src;
  });
}

function cooldownRemainingMs() {
  try {
    const last = Number(window.localStorage.getItem(COOLDOWN_KEY));
    return last ? Math.max(0, last + COOLDOWN_MS - Date.now()) : 0;
  } catch {
    return 0; // storage blocked (e.g. private browsing): rely on the server cap
  }
}

function rememberSubmission() {
  try {
    window.localStorage.setItem(COOLDOWN_KEY, String(Date.now()));
  } catch {
    // ignore; see cooldownRemainingMs
  }
}
