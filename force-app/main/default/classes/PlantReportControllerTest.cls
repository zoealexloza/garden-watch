@IsTest
private class PlantReportControllerTest {
  private static final String JPEG = EncodingUtil.base64Encode(
    EncodingUtil.convertFromHex('FFD8FFE000104A464946')
  );

  private static PlantReportController.ReportResult submit(
    RoboflowHttpMock mock
  ) {
    RoboflowClient.settingsOverride = RoboflowHttpMock.testSettings();
    Test.setMock(HttpCalloutMock.class, mock);
    Test.startTest();
    PlantReportController.ReportResult result = PlantReportController.submitReport(
      JPEG,
      'tomato-row-3'
    );
    Test.stopTest();
    return result;
  }

  @IsTest
  static void confidentBlightShowsDiagnosisCareTipAndNotifiesStaff() {
    PlantReportController.ReportResult result = submit(
      new RoboflowHttpMock(
        200,
        RoboflowHttpMock.classificationResponse('tomato_early_blight', 0.93)
      )
    );

    Diagnosis_Class__mdt expected = Diagnosis_Class__mdt.getInstance(
      'tomato_early_blight'
    );
    Assert.areEqual(PlantReportController.OUTCOME_DIAGNOSED, result.outcome);
    Assert.areEqual('Tomato Early Blight', result.title);
    Assert.areEqual(expected.Visitor_Message__c, result.message);
    Assert.areEqual(expected.Care_Tip__c, result.careTip);
    Assert.areEqual(93.00, result.confidence);
    Assert.isTrue(result.staffNotified);
  }

  @IsTest
  static void confidentHealthyThanksVisitorWithoutCase() {
    PlantReportController.ReportResult result = submit(
      new RoboflowHttpMock(
        200,
        RoboflowHttpMock.classificationResponse('potato_healthy', 0.9)
      )
    );

    Assert.areEqual(PlantReportController.OUTCOME_DIAGNOSED, result.outcome);
    Assert.areEqual('Potato Healthy', result.title);
    Assert.areEqual(
      Diagnosis_Class__mdt.getInstance('potato_healthy').Visitor_Message__c,
      result.message
    );
    Assert.isFalse(result.staffNotified);
  }

  @IsTest
  static void lowConfidenceShowsBestGuessButNoDiagnosis() {
    PlantReportController.ReportResult result = submit(
      new RoboflowHttpMock(
        200,
        RoboflowHttpMock.classificationResponse('tomato_late_blight', 0.45)
      )
    );

    Assert.areEqual(PlantReportController.OUTCOME_REVIEW, result.outcome);
    Assert.areEqual(
      'Tomato Late Blight',
      result.diagnosisLabel,
      'Shown as a best guess'
    );
    Assert.areEqual(45.00, result.confidence);
    Assert.isNull(result.careTip, 'No care advice for an uncertain result');
    Assert.isTrue(result.staffNotified);
  }

  @IsTest
  static void unknownClassIsReviewWithoutLabel() {
    PlantReportController.ReportResult result = submit(
      new RoboflowHttpMock(
        200,
        RoboflowHttpMock.classificationResponse('placeholder', 0.99)
      )
    );

    Assert.areEqual(PlantReportController.OUTCOME_REVIEW, result.outcome);
    Assert.isNull(result.diagnosisLabel);
  }

  @IsTest
  static void calloutFailureIsFriendly() {
    PlantReportController.ReportResult result = submit(
      new RoboflowHttpMock(503, 'Service Unavailable')
    );

    Assert.areEqual(PlantReportController.OUTCOME_FAILED, result.outcome);
    Assert.isFalse(
      result.message.contains('503'),
      'No internal details for visitors'
    );
    Assert.isTrue(result.staffNotified);
  }

  @IsTest
  static void invalidImageReturnsVisitorSafeMessage() {
    try {
      PlantReportController.submitReport(
        EncodingUtil.base64Encode(Blob.valueOf('GIF89a')),
        null
      );
      Assert.fail('Expected AuraHandledException');
    } catch (AuraHandledException e) {
      Assert.areEqual('The photo must be a JPEG or PNG.', e.getMessage());
    }
  }

  @IsTest
  static void hourlyCapStopsNewReports() {
    Roboflow_Workflow__mdt settings = RoboflowHttpMock.testSettings();
    settings.Max_Requests_Per_Hour__c = 1;
    RoboflowClient.settingsOverride = settings;
    insert as system new Plant_Diagnosis__c(Status__c = 'Completed');
    RoboflowHttpMock mock = new RoboflowHttpMock(200, '{}');
    Test.setMock(HttpCalloutMock.class, mock);

    try {
      PlantReportController.submitReport(JPEG, null);
      Assert.fail('Expected AuraHandledException');
    } catch (AuraHandledException e) {
      Assert.isTrue(
        e.getMessage().contains('a lot of reports'),
        e.getMessage()
      );
    }
    Assert.areEqual(
      0,
      mock.callCount,
      'No Roboflow call once the cap is reached'
    );
  }

  @IsTest
  static void blightWithoutCaseDoesNotClaimStaffWereNotified() {
    Plant_Diagnosis__c record = new Plant_Diagnosis__c(
      Status__c = 'Completed',
      Diagnosis__c = 'tomato_late_blight',
      Confidence__c = 95
    );
    // Needs_Expert_Review__c is a formula; build the in-memory record as the service would return it.
    record = (Plant_Diagnosis__c) JSON.deserialize(
      JSON.serialize(record).removeEnd('}') +
      ',"Needs_Expert_Review__c":false}',
      Plant_Diagnosis__c.class
    );

    PlantReportController.ReportResult result = PlantReportController.toResult(
      record
    );

    Assert.isFalse(result.staffNotified);
    Assert.isFalse(result.message.contains('notified'), result.message);
  }

  /** Builds a diagnosis as the service returns it (formula and flow-set fields included). */
  private static Plant_Diagnosis__c repeatRecord(String status, String diagnosis, Boolean needsReview) {
    Plant_Diagnosis__c record = new Plant_Diagnosis__c(
      Status__c = status,
      Diagnosis__c = diagnosis,
      Confidence__c = 95,
      Care_Tip__c = 'Bag and bin affected leaves.',
      Repeat_Report__c = true,
      Case__c = '500000000000001AAA' // any Case id: the report joined an open Case
    );
    return (Plant_Diagnosis__c) JSON.deserialize(
      JSON.serialize(record).removeEnd('}') +
      ',"Needs_Expert_Review__c":' + needsReview + '}',
      Plant_Diagnosis__c.class
    );
  }

  @IsTest
  static void repeatReportTellsVisitorStaffAlreadyKnow() {
    PlantReportController.ReportResult diagnosed = PlantReportController.toResult(
      repeatRecord('Completed', 'tomato_late_blight', false)
    );
    Assert.areEqual(PlantReportController.OUTCOME_DIAGNOSED, diagnosed.outcome);
    Assert.areEqual('Tomato Late Blight', diagnosed.title, 'Still shows what the model saw');
    Assert.areEqual('Bag and bin affected leaves.', diagnosed.careTip, 'Care tip still shown');
    Assert.isTrue(diagnosed.staffNotified);
    Assert.isTrue(diagnosed.message.contains(PlantReportController.ALREADY_KNOWN), diagnosed.message);

    PlantReportController.ReportResult review = PlantReportController.toResult(
      repeatRecord('Completed', 'tomato_late_blight', true)
    );
    Assert.areEqual(PlantReportController.OUTCOME_REVIEW, review.outcome);
    Assert.isTrue(review.message.contains(PlantReportController.ALREADY_KNOWN), review.message);

    PlantReportController.ReportResult failed = PlantReportController.toResult(
      repeatRecord('Failed', null, true)
    );
    Assert.areEqual(PlantReportController.OUTCOME_FAILED, failed.outcome);
    Assert.isTrue(failed.message.contains(PlantReportController.ALREADY_KNOWN), failed.message);
  }
}
