/**
 * Calls one Roboflow Workflow with one image and turns the response into a Result.
 * Which workflow is set by a Roboflow_Workflow__mdt record, so a second workflow
 * (e.g. pest sightings) needs only a new record, not new callout code.
 *
 * This class does the HTTP call and parsing only. It does no DML, so callers can make
 * several callouts before writing anything (Apex does not allow a callout after
 * uncommitted DML in the same transaction).
 *
 * Request contract (Roboflow serverless Workflows API):
 *   POST https://serverless.roboflow.com/infer/workflows/{workspace}/{workflowId}
 *   { "api_key": "...", "inputs": { "image": { "type": "base64", "value": "..." } } }
 *
 * Response contract (confirmed against the deployed plant-health workflow):
 *   { "outputs": [ { "model_output": { "top": "tomato_early_blight", "confidence": 0.93, ... } } ] }
 * One entry in "outputs" per input image; we send one image. "model_output" is the
 * classification block's output: "top" is the most likely class, "confidence" its 0-1 score.
 * Other fields (inference_id, predictions, ...) are ignored, so new fields added by
 * Roboflow don't break parsing. The "predictions" list only holds classes above the
 * workflow's 0.1 threshold, so its length varies; "top" is always the one to use.
 *
 * Care tips are not part of the workflow. They live in Diagnosis_Class__mdt so staff
 * can edit them without touching the model.
 */
public with sharing class RoboflowClient {
  @TestVisible
  private static final String NAMED_CREDENTIAL = 'Roboflow';
  @TestVisible
  private static final String EXTERNAL_CREDENTIAL = 'Roboflow';
  @TestVisible
  private static final String API_KEY_PARAMETER = 'ApiKey';
  /** Name given to the model block's output in the workflow. */
  @TestVisible
  private static final String MODEL_OUTPUT = 'model_output';
  /** Roboflow caps a serverless workflow run at 20 s; allow some network time on top. */
  @TestVisible
  private static final Integer TIMEOUT_MS = 30000;

  /** Lets tests run without depending on the deployed workflow records. */
  @TestVisible
  private static Roboflow_Workflow__mdt settingsOverride;

  private final String workspace;
  private final String workflowId;

  /** @param workflowName DeveloperName of a Roboflow_Workflow__mdt record, e.g. 'Plant_Health'. */
  public RoboflowClient(String workflowName) {
    this(workflowName, getSettings(workflowName));
  }

  /** The settings record for a workflow, or null if there is none. */
  public static Roboflow_Workflow__mdt getSettings(String workflowName) {
    return settingsOverride != null
      ? settingsOverride
      : Roboflow_Workflow__mdt.getInstance(workflowName);
  }

  @TestVisible
  private RoboflowClient(String workflowName, Roboflow_Workflow__mdt settings) {
    if (
      settings == null ||
      String.isBlank(settings.Workspace__c) ||
      String.isBlank(settings.Workflow_Id__c)
    ) {
      throw new RoboflowException(
        'Roboflow Workflow "' +
          workflowName +
          '" must exist and set Workspace__c and Workflow_Id__c.'
      );
    }
    this.workspace = settings.Workspace__c.trim();
    this.workflowId = settings.Workflow_Id__c.trim();
  }

  /**
   * Sends one image to the workflow and returns its diagnosis.
   * Takes base64 because that is what the browser sends; decoding to a Blob and
   * re-encoding would double the image's heap use for nothing.
   * Throws RoboflowException on a bad response; CalloutException on timeout.
   */
  public Result diagnose(String imageBase64) {
    if (String.isBlank(imageBase64)) {
      throw new RoboflowException('No image data to send.');
    }

    HttpRequest req = new HttpRequest();
    req.setEndpoint(
      'callout:' +
        NAMED_CREDENTIAL +
        '/infer/workflows/' +
        EncodingUtil.urlEncode(workspace, 'UTF-8') +
        '/' +
        EncodingUtil.urlEncode(workflowId, 'UTF-8')
    );
    req.setMethod('POST');
    req.setHeader('Content-Type', 'application/json');
    req.setTimeout(TIMEOUT_MS);
    req.setBody(buildBody(imageBase64));

    HttpResponse res = new Http().send(req);
    if (res.getStatusCode() != 200) {
      throw new RoboflowException(
        'Roboflow returned HTTP ' +
          res.getStatusCode() +
          ': ' +
          String.valueOf(res.getBody()).left(1000)
      );
    }
    return parse(res.getBody());
  }

  /**
   * The Workflows API takes the key in the JSON body, not a header. The value is a
   * Named Credential merge field: the platform swaps in the secret as the request
   * leaves Salesforce, so the key never appears in Apex, debug logs or source control.
   *
   * Built by concatenation rather than JSON.serialize so the base64 string is copied
   * one less time; images are the largest thing on the heap here.
   */
  @TestVisible
  private static String buildBody(String imageBase64) {
    return '{"api_key":"{!$Credential.' +
      EXTERNAL_CREDENTIAL +
      '.' +
      API_KEY_PARAMETER +
      '}","inputs":{"image":{"type":"base64","value":"' +
      imageBase64 +
      '"}}}';
  }

  @TestVisible
  private static Result parse(String body) {
    Map<String, Object> modelOutput;
    try {
      Map<String, Object> root = (Map<String, Object>) JSON.deserializeUntyped(
        body
      );
      List<Object> outputs = (List<Object>) root.get('outputs');
      modelOutput = (outputs == null || outputs.isEmpty())
        ? null
        : (Map<String, Object>) ((Map<String, Object>) outputs[0])
            .get(MODEL_OUTPUT);
    } catch (Exception e) {
      // Bad JSON or an unexpected shape (TypeException on a cast).
      throw new RoboflowException(
        'Could not read Roboflow response: ' + e.getMessage()
      );
    }
    if (
      modelOutput == null || String.isBlank((String) modelOutput.get('top'))
    ) {
      throw new RoboflowException(
        'Roboflow response has no ' +
          MODEL_OUTPUT +
          '.top. Check the workflow output names.'
      );
    }

    // Single-label classification: the model scores every class and reports the
    // highest as "top". "confidence" is how sure it is of that one class (0-1).
    Result result = new Result();
    result.diagnosis = (String) modelOutput.get('top');
    result.confidence = toDecimal(modelOutput.get('confidence'));
    result.rawResponse = body;
    return result;
  }

  private static Decimal toDecimal(Object value) {
    return value == null ? 0 : Decimal.valueOf(String.valueOf(value));
  }

  public class Result {
    public String diagnosis;
    /** 0 to 1, as Roboflow returns it. */
    public Decimal confidence;
    public String rawResponse;
  }
}
