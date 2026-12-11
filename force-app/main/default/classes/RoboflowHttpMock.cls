/**
 * Fake Roboflow endpoint for tests. Returns a fixed status and body and keeps the
 * last request so tests can check what was sent.
 */
@IsTest
public class RoboflowHttpMock implements HttpCalloutMock {
  public Integer statusCode;
  public String body;
  public HttpRequest lastRequest;
  public Integer callCount = 0;

  public RoboflowHttpMock(Integer statusCode, String body) {
    this.statusCode = statusCode;
    this.body = body;
  }

  public HttpResponse respond(HttpRequest req) {
    lastRequest = req;
    callCount++;
    HttpResponse res = new HttpResponse();
    res.setStatusCode(statusCode);
    res.setHeader('Content-Type', 'application/json');
    res.setBody(body);
    return res;
  }

  /** Response in the shape the deployed plant-health workflow returns. */
  public static String classificationResponse(
    String topClass,
    Decimal confidence
  ) {
    Map<String, Object> modelOutput = new Map<String, Object>{
      'inference_id' => '2b864118-ee94-43ab-8878-3043d5c08eef',
      'time' => 0.0114,
      'image' => new Map<String, Object>{ 'width' => 256, 'height' => 256 },
      'predictions' => new List<Object>{
        new Map<String, Object>{
          'class' => topClass,
          'class_id' => 0,
          'confidence' => confidence
        }
      },
      'top' => topClass,
      'confidence' => confidence,
      'prediction_type' => 'classification',
      'parent_id' => 'image',
      'root_parent_id' => 'image'
    };
    return JSON.serialize(
      new Map<String, Object>{
        'outputs' => new List<Object>{
          new Map<String, Object>{ 'model_output' => modelOutput }
        }
      }
    );
  }

  public static Roboflow_Workflow__mdt testSettings() {
    return new Roboflow_Workflow__mdt(
      DeveloperName = 'Plant_Health',
      Workspace__c = 'test-workspace',
      Workflow_Id__c = 'test-workflow',
      Confidence_Threshold__c = 70,
      Max_Requests_Per_Hour__c = 60
    );
  }
}
