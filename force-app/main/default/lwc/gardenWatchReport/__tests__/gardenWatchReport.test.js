// Tests wait on FileReader and image loading with timers, which the LWC rules forbid in components.
/* eslint-disable @lwc/lwc/no-async-operation, no-await-in-loop */
import { createElement } from "lwc";
import { CurrentPageReference } from "lightning/navigation";
import GardenWatchReport, {
  checkFile,
  COOLDOWN_KEY,
  MAX_ORIGINAL_BYTES
} from "c/gardenWatchReport";
import submitReport from "@salesforce/apex/PlantReportController.submitReport";

jest.mock(
  "@salesforce/apex/PlantReportController.submitReport",
  () => ({ default: jest.fn() }),
  { virtual: true }
);

const RESIZED_DATA_URL = "data:image/jpeg;base64,/9j/4AAQSkZJRg==";

// jsdom can't decode images or draw on a canvas, so stand in for both.
// Like Chrome, the stand-in Image can't decode HEIC.
beforeAll(() => {
  global.Image = class {
    set src(value) {
      this.naturalWidth = 4000;
      this.naturalHeight = 3000;
      const decodable = !value.startsWith("data:image/heic");
      setTimeout(() => (decodable ? this.onload() : this.onerror()));
    }
  };
  HTMLCanvasElement.prototype.getContext = () => ({
    fillRect() {},
    drawImage() {}
  });
  HTMLCanvasElement.prototype.toDataURL = () => RESIZED_DATA_URL;
});

afterEach(() => {
  while (document.body.firstChild) {
    document.body.removeChild(document.body.firstChild);
  }
  jest.clearAllMocks();
  window.localStorage.clear();
});

const flush = () => new Promise((resolve) => setTimeout(resolve, 0));

async function render(bed) {
  const element = createElement("c-garden-watch-report", {
    is: GardenWatchReport
  });
  document.body.appendChild(element);
  CurrentPageReference.emit({ state: bed ? { bed } : {} });
  await flush();
  return element;
}

async function choosePhoto(element, file) {
  const input = element.shadowRoot.querySelector("input[type=file]");
  Object.defineProperty(input, "files", { value: [file] });
  input.dispatchEvent(new CustomEvent("change"));
  // FileReader, then image load, then re-render
  for (let i = 0; i < 5; i++) {
    await flush();
  }
}

async function clickButton(element, label) {
  const button = [
    ...element.shadowRoot.querySelectorAll("lightning-button")
  ].find((b) => b.label === label);
  button.click();
  for (let i = 0; i < 3; i++) {
    await flush();
  }
}

const leaf = (name = "leaf.jpg", type = "image/jpeg") =>
  new File(["fake-bytes"], name, { type });

describe("c-garden-watch-report", () => {
  it("shows photo tips and the bed from the QR code link", async () => {
    const element = await render("tomato-row-3");

    expect(element.shadowRoot.querySelector(".gw-tips").textContent).toContain(
      "single leaf"
    );
    expect(element.shadowRoot.querySelector(".gw-bed").textContent).toBe(
      "Location: tomato row 3"
    );
  });

  it("resizes the photo, sends it with the bed, and shows a confident result", async () => {
    submitReport.mockResolvedValue({
      outcome: "diagnosed",
      title: "Tomato Early Blight",
      message:
        "This looks like early blight. Our plant team has been notified.",
      diagnosisLabel: "Tomato Early Blight",
      confidence: 96.4,
      careTip: "Remove spotted lower leaves.",
      staffNotified: true
    });
    const element = await render("tomato-row-3");

    await choosePhoto(element, leaf());
    expect(element.shadowRoot.querySelector(".gw-preview").src).toBe(
      RESIZED_DATA_URL
    );

    await clickButton(element, "Send report");

    expect(submitReport).toHaveBeenCalledWith({
      imageBase64: "/9j/4AAQSkZJRg==",
      bed: "tomato-row-3"
    });
    const result = element.shadowRoot.querySelector(".gw-result");
    expect(result.classList).toContain("gw-result_diagnosed");
    expect(result.querySelector(".gw-result-title").textContent).toBe(
      "Tomato Early Blight"
    );
    expect(result.querySelector(".gw-confidence").textContent).toBe(
      "Model confidence: 96%"
    );
    expect(result.querySelector(".gw-care-tip").textContent).toContain(
      "Remove spotted lower leaves."
    );
  });

  it("presents an uncertain result as a best guess for an expert", async () => {
    submitReport.mockResolvedValue({
      outcome: "review",
      title: "Thanks, we'll take a closer look",
      message: "Our model isn't sure about this one.",
      diagnosisLabel: "Tomato Late Blight",
      confidence: 45,
      staffNotified: true
    });
    const element = await render();

    await choosePhoto(element, leaf());
    await clickButton(element, "Send report");

    const result = element.shadowRoot.querySelector(".gw-result");
    expect(result.classList).toContain("gw-result_review");
    expect(result.querySelector(".gw-confidence").textContent).toBe(
      "Best guess: Tomato Late Blight (45% confident)"
    );
    expect(result.querySelector(".gw-care-tip")).toBeNull();
  });

  it("shows the server's message when the report is rejected", async () => {
    submitReport.mockRejectedValue({
      body: { message: "The photo must be a JPEG or PNG." }
    });
    const element = await render();

    await choosePhoto(element, leaf());
    await clickButton(element, "Send report");

    expect(element.shadowRoot.querySelector(".gw-error").textContent).toBe(
      "The photo must be a JPEG or PNG."
    );
    expect(element.shadowRoot.querySelector(".gw-result")).toBeNull();
  });

  it("asks the visitor to wait between reports", async () => {
    window.localStorage.setItem(COOLDOWN_KEY, String(Date.now()));
    const element = await render();

    await choosePhoto(element, leaf());
    await clickButton(element, "Send report");

    expect(submitReport).not.toHaveBeenCalled();
    expect(element.shadowRoot.querySelector(".gw-error").textContent).toContain(
      "Please wait"
    );
  });

  it("explains when the browser can't open the photo", async () => {
    const element = await render();

    // The stand-in Image, like Chrome, can't decode HEIC.
    await choosePhoto(
      element,
      new File(["heic-bytes"], "IMG_0001.heic", { type: "image/heic" })
    );

    expect(element.shadowRoot.querySelector(".gw-error").textContent).toContain(
      "Most Compatible"
    );
    expect(element.shadowRoot.querySelector(".gw-preview")).toBeNull();
  });

  it("rejects files that are not photos or are too large", () => {
    expect(checkFile(leaf("notes.pdf", "application/pdf"))).toContain(
      "Please choose a photo"
    );
    expect(checkFile(leaf("leaf.heic", ""))).toBeNull(); // some browsers leave HEIC's type blank
    const huge = leaf();
    Object.defineProperty(huge, "size", { value: MAX_ORIGINAL_BYTES + 1 });
    expect(checkFile(huge)).toContain("too large");
    expect(checkFile(leaf())).toBeNull();
  });
});
