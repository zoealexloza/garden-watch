@IsTest
private class RoboflowClientTest {
  private static final String IMAGE = EncodingUtil.base64Encode(
    Blob.valueOf('fake-jpeg-bytes')
  );

  private static RoboflowClient newClient() {
    return new RoboflowClient('Plant_Health', RoboflowHttpMock.testSettings());
  }

  @IsTest
  static void sendsImageToWorkflowEndpointWithCredentialMergeField() {
    RoboflowHttpMock mock = new RoboflowHttpMock(
      200,
      RoboflowHttpMock.classificationResponse('tomato_early_blight', 0.91)
    );
    Test.setMock(HttpCalloutMock.class, mock);

    Test.startTest();
    newClient().diagnose(IMAGE);
    Test.stopTest();

    HttpRequest req = mock.lastRequest;
    Assert.areEqual('POST', req.getMethod());
    Assert.areEqual(
      'callout:Roboflow/infer/workflows/test-workspace/test-workflow',
      req.getEndpoint()
    );
    Map<String, Object> body = (Map<String, Object>) JSON.deserializeUntyped(
      req.getBody()
    );
    Assert.areEqual(
      '{!$Credential.Roboflow.ApiKey}',
      body.get('api_key'),
      'The key must be a merge field, never a literal'
    );
    Map<String, Object> imageInput = (Map<String, Object>) ((Map<String, Object>) body.get(
        'inputs'
      ))
      .get('image');
    Assert.areEqual('base64', imageInput.get('type'));
    Assert.areEqual(IMAGE, imageInput.get('value'));
  }

  @IsTest
  static void parsesClassificationResponse() {
    Test.setMock(
      HttpCalloutMock.class,
      new RoboflowHttpMock(
        200,
        RoboflowHttpMock.classificationResponse('tomato_early_blight', 0.913)
      )
    );

    Test.startTest();
    RoboflowClient.Result result = newClient().diagnose(IMAGE);
    Test.stopTest();

    Assert.areEqual('tomato_early_blight', result.diagnosis);
    Assert.areEqual(0.913, result.confidence);
    Assert.isNotNull(result.rawResponse);
  }

  @IsTest
  static void httpErrorThrowsWithStatusAndBody() {
    Test.setMock(
      HttpCalloutMock.class,
      new RoboflowHttpMock(401, '{"message":"Unauthorized api_key"}')
    );

    Test.startTest();
    try {
      newClient().diagnose(IMAGE);
      Assert.fail('Expected RoboflowException');
    } catch (RoboflowException e) {
      Assert.isTrue(e.getMessage().contains('401'), e.getMessage());
      Assert.isTrue(e.getMessage().contains('Unauthorized'), e.getMessage());
    }
    Test.stopTest();
  }

  @IsTest
  static void responseWithoutModelOutputThrows() {
    for (
      String body : new List<String>{
        '{"outputs":[{"something_else":1}]}',
        '{"outputs":[]}',
        '{"outputs":[{"model_output":{"confidence":0.5}}]}'
      }
    ) {
      try {
        RoboflowClient.parse(body);
        Assert.fail('Expected RoboflowException for ' + body);
      } catch (RoboflowException e) {
        Assert.isTrue(e.getMessage().contains('model_output'), e.getMessage());
      }
    }
  }

  @IsTest
  static void parsesRealSampleResponse() {
    // Copied from the deployed workflow (see CLAUDE.md), plus an unknown extra field.
    String sample =
      '{"outputs":[{"model_output":{"inference_id":"2b864118-ee94-43ab-8878-3043d5c08eef",' +
      '"time":0.0114,"image":{"width":256,"height":256},' +
      '"predictions":[{"class":"tomato_early_blight","class_id":0,"confidence":1.0}],' +
      '"top":"tomato_early_blight","confidence":1.0,"prediction_type":"classification",' +
      '"parent_id":"image","root_parent_id":"image","resolved_model":"some-new-field"}}]}';

    RoboflowClient.Result result = RoboflowClient.parse(sample);

    Assert.areEqual('tomato_early_blight', result.diagnosis);
    Assert.isTrue(
      result.confidence == 1,
      'confidence was ' + result.confidence
    );
  }

  @IsTest
  static void topIsUsedEvenWhenSeveralClassesAreListed() {
    String body =
      '{"outputs":[{"model_output":{"predictions":[' +
      '{"class":"tomato_early_blight","confidence":0.55},' +
      '{"class":"tomato_late_blight","confidence":0.4}],' +
      '"top":"tomato_early_blight","confidence":0.55}}]}';

    RoboflowClient.Result result = RoboflowClient.parse(body);

    Assert.areEqual('tomato_early_blight', result.diagnosis);
    Assert.areEqual(0.55, result.confidence);
  }

  @IsTest
  static void malformedJsonThrowsRoboflowException() {
    try {
      RoboflowClient.parse('<html>Bad gateway</html>');
      Assert.fail('Expected RoboflowException');
    } catch (RoboflowException e) {
      Assert.isTrue(
        e.getMessage().startsWith('Could not read'),
        e.getMessage()
      );
    }
  }

  @IsTest
  static void wrongShapeIsReportedAsUnreadable() {
    try {
      RoboflowClient.parse(
        '{"outputs":[{"model_output":["not","an","object"]}]}'
      );
      Assert.fail('Expected RoboflowException');
    } catch (RoboflowException e) {
      Assert.isTrue(
        e.getMessage().startsWith('Could not read'),
        e.getMessage()
      );
    }
  }

  @IsTest
  static void missingSettingsThrow() {
    Roboflow_Workflow__mdt settings = RoboflowHttpMock.testSettings();
    settings.Workflow_Id__c = null;
    try {
      new RoboflowClient('Plant_Health', settings);
      Assert.fail('Expected RoboflowException');
    } catch (RoboflowException e) {
      Assert.isTrue(e.getMessage().contains('Workflow_Id__c'), e.getMessage());
    }
  }

  @IsTest
  static void unknownWorkflowThrows() {
    try {
      new RoboflowClient('No_Such_Workflow');
      Assert.fail('Expected RoboflowException');
    } catch (RoboflowException e) {
      Assert.isTrue(
        e.getMessage().contains('No_Such_Workflow'),
        e.getMessage()
      );
    }
  }

  @IsTest
  static void emptyImageThrowsWithoutCallout() {
    RoboflowHttpMock mock = new RoboflowHttpMock(200, '{}');
    Test.setMock(HttpCalloutMock.class, mock);
    try {
      newClient().diagnose('');
      Assert.fail('Expected RoboflowException');
    } catch (RoboflowException e) {
      Assert.areEqual(0, mock.callCount);
    }
  }
}
