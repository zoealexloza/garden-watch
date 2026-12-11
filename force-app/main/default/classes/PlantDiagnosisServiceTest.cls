@IsTest
private class PlantDiagnosisServiceTest {
  private static final String USERNAME = 'garden-watch-visitor@plant-health.test';
  // Starts with the JPEG signature (FF D8 FF E0) so it passes the file type check.
  private static final String JPEG = EncodingUtil.base64Encode(
    EncodingUtil.convertFromHex('FFD8FFE000104A464946')
  );

  /**
   * Guest users can't be created in tests, so the tests run as a Standard User with
   * only the guest permission set: no access to Plant_Diagnosis__c at all. That
   * proves the service works with the minimal access the site guest user gets.
   */
  @TestSetup
  static void makeUser() {
    User visitor = new User(
      Username = USERNAME,
      LastName = 'Visitor',
      Email = 'visitor@plant-health.test',
      Alias = 'visitor',
      ProfileId = [SELECT Id FROM Profile WHERE Name = 'Standard User']
      .Id,
      TimeZoneSidKey = 'America/New_York',
      LocaleSidKey = 'en_US',
      EmailEncodingKey = 'UTF-8',
      LanguageLocaleKey = 'en_US'
    );
    insert visitor;
    insert new PermissionSetAssignment(
      AssigneeId = visitor.Id,
      PermissionSetId = [
        SELECT Id
        FROM PermissionSet
        WHERE Name = 'Plant_Health_Guest'
      ]
      .Id
    );
  }

  private static User visitor() {
    return [SELECT Id FROM User WHERE Username = :USERNAME];
  }

  private static Plant_Diagnosis__c reload(Id recordId) {
    return [
      SELECT
        Status__c,
        Diagnosis__c,
        Plant__c,
        Condition__c,
        Confidence__c,
        Care_Tip__c,
        Bed__c,
        Raw_Response__c,
        Error_Message__c,
        Needs_Expert_Review__c,
        Case__c,
        Repeat_Report__c
      FROM Plant_Diagnosis__c
      WHERE Id = :recordId
      WITH SYSTEM_MODE
    ];
  }

  private static Plant_Diagnosis__c submitAsVisitor(
    RoboflowHttpMock mock,
    String bed
  ) {
    RoboflowClient.settingsOverride = RoboflowHttpMock.testSettings();
    Test.setMock(HttpCalloutMock.class, mock);
    Plant_Diagnosis__c saved;
    System.runAs(visitor()) {
      Test.startTest();
      saved = PlantDiagnosisService.submit(JPEG, bed);
      Test.stopTest();
    }
    return reload(saved.Id);
  }

  /** The routing flow runs during the insert; check the Case it opened. */
  private static void assertCase(
    Plant_Diagnosis__c record,
    String queueName,
    String priority
  ) {
    Assert.isNull(record.Error_Message__c, 'Routing should not have failed');
    Assert.isNotNull(record.Case__c, 'Expected a Case');
    Case c = [
      SELECT Priority, Origin, Subject, OwnerId
      FROM Case
      WHERE Id = :record.Case__c
      WITH SYSTEM_MODE
    ];
    Assert.areEqual(
      queueId(queueName),
      c.OwnerId,
      'Case should be owned by ' + queueName
    );
    Assert.areEqual(priority, c.Priority);
    Assert.areEqual('Web', c.Origin);
    Assert.isTrue(c.Subject.startsWith('Plant report: '), c.Subject);
  }

  private static Id queueId(String developerName) {
    return [
      SELECT Id
      FROM Group
      WHERE DeveloperName = :developerName AND Type = 'Queue'
      WITH SYSTEM_MODE
    ]
    .Id;
  }

  private static Decimal threshold() {
    return Roboflow_Workflow__mdt.getInstance(PlantDiagnosisService.WORKFLOW)
      .Confidence_Threshold__c;
  }

  @IsTest
  static void confidentResultIsSavedWithPhotoAndBed() {
    Plant_Diagnosis__c record = submitAsVisitor(
      new RoboflowHttpMock(
        200,
        RoboflowHttpMock.classificationResponse('tomato_late_blight', 0.9734)
      ),
      'tomato-row-3'
    );

    Assert.areEqual('Completed', record.Status__c);
    Assert.areEqual('tomato_late_blight', record.Diagnosis__c);
    Assert.areEqual('Tomato', record.Plant__c);
    Assert.areEqual('Late Blight', record.Condition__c);
    Assert.areEqual(97.34, record.Confidence__c, 'Stored as a percent');
    Assert.areEqual(
      Diagnosis_Class__mdt.getInstance('tomato_late_blight').Care_Tip__c,
      record.Care_Tip__c
    );
    Assert.isNotNull(record.Care_Tip__c);
    Assert.areEqual('tomato-row-3', record.Bed__c);
    Assert.isNotNull(record.Raw_Response__c);
    Assert.isFalse(record.Needs_Expert_Review__c);
    assertCase(record, 'Plant_Care_Team', 'High');
    Assert.areEqual(
      'Plant report: Tomato Late Blight at tomato-row-3',
      [SELECT Subject FROM Case WHERE Id = :record.Case__c WITH SYSTEM_MODE]
      .Subject
    );

    List<ContentDocumentLink> files = [
      SELECT
        ContentDocument.LatestPublishedVersion.FileExtension
      FROM ContentDocumentLink
      WHERE LinkedEntityId = :record.Id
      WITH SYSTEM_MODE
    ];
    Assert.areEqual(1, files.size(), 'The photo is attached to the record');
    Assert.areEqual(
      'jpg',
      files[0].ContentDocument.LatestPublishedVersion.FileExtension
    );
  }

  @IsTest
  static void lowConfidenceResultNeedsExpertReview() {
    Plant_Diagnosis__c record = submitAsVisitor(
      new RoboflowHttpMock(
        200,
        RoboflowHttpMock.classificationResponse('potato_healthy', 0.41)
      ),
      null
    );

    Assert.areEqual('Healthy', record.Condition__c);
    Assert.areEqual(41.00, record.Confidence__c);
    Assert.isTrue(
      41.00 < threshold(),
      'Test assumes the deployed threshold is above 41%'
    );
    Assert.isTrue(
      record.Needs_Expert_Review__c,
      'Low confidence goes to review whatever the class'
    );
    // Healthy has no class priority, so the review Case falls back to Medium.
    assertCase(record, 'Expert_Review', 'Medium');
  }

  @IsTest
  static void lowConfidenceBlightKeepsItsPriorityInExpertReview() {
    Plant_Diagnosis__c record = submitAsVisitor(
      new RoboflowHttpMock(
        200,
        RoboflowHttpMock.classificationResponse('potato_late_blight', 0.5)
      ),
      null
    );

    Assert.isTrue(record.Needs_Expert_Review__c);
    assertCase(record, 'Expert_Review', 'High');
  }

  @IsTest
  static void confidentEarlyBlightGoesToPlantCareAtMedium() {
    Plant_Diagnosis__c record = submitAsVisitor(
      new RoboflowHttpMock(
        200,
        RoboflowHttpMock.classificationResponse('potato_early_blight', 0.88)
      ),
      'potato-bed-2'
    );

    assertCase(record, 'Plant_Care_Team', 'Medium');
  }

  @IsTest
  static void confidentHealthyResultOpensNoCase() {
    Plant_Diagnosis__c record = submitAsVisitor(
      new RoboflowHttpMock(
        200,
        RoboflowHttpMock.classificationResponse('tomato_healthy', 0.96)
      ),
      null
    );

    Assert.areEqual('Completed', record.Status__c);
    Assert.isFalse(record.Needs_Expert_Review__c);
    Assert.isNull(record.Case__c);
    Assert.isNull(record.Error_Message__c);
    Assert.areEqual(0, [SELECT COUNT() FROM Case WITH SYSTEM_MODE]);
  }

  @IsTest
  static void unknownClassNeedsExpertReview() {
    Plant_Diagnosis__c record = submitAsVisitor(
      new RoboflowHttpMock(
        200,
        RoboflowHttpMock.classificationResponse('pepper_bacterial_spot', 0.99)
      ),
      null
    );

    Assert.areEqual('Completed', record.Status__c);
    Assert.areEqual('pepper_bacterial_spot', record.Diagnosis__c);
    Assert.isNull(record.Condition__c);
    Assert.isTrue(record.Needs_Expert_Review__c);
    assertCase(record, 'Expert_Review', 'Medium');
  }

  @IsTest
  static void placeholderClassIsTreatedAsUnknown() {
    // The source dataset left a "placeholder" class in the model. It has no
    // Diagnosis_Class__mdt record on purpose, so it is handled like any unknown class.
    RoboflowClient.Result result = new RoboflowClient.Result();
    result.diagnosis = 'placeholder';
    result.confidence = 0.95;
    Plant_Diagnosis__c record = new Plant_Diagnosis__c();

    PlantDiagnosisService.applyResult(record, result);

    Assert.areEqual('placeholder', record.Diagnosis__c);
    Assert.isNull(record.Plant__c);
    Assert.isNull(
      record.Condition__c,
      'Blank condition flags the record for expert review'
    );
  }

  @IsTest
  static void calloutFailureStillSavesReportForReview() {
    Plant_Diagnosis__c record = submitAsVisitor(
      new RoboflowHttpMock(500, 'Internal Server Error'),
      'potato-bed-1'
    );

    Assert.areEqual('Failed', record.Status__c);
    Assert.isTrue(
      record.Error_Message__c.contains('500'),
      record.Error_Message__c
    );
    Assert.isNull(record.Diagnosis__c);
    Assert.areEqual('potato-bed-1', record.Bed__c);
    Assert.isTrue(record.Needs_Expert_Review__c);
    Assert.isNotNull(
      record.Case__c,
      'A failed diagnosis still reaches a person'
    );
    Case c = [
      SELECT Subject, OwnerId
      FROM Case
      WHERE Id = :record.Case__c
      WITH SYSTEM_MODE
    ];
    Assert.areEqual(
      'Plant report: diagnosis failed at potato-bed-1',
      c.Subject
    );
    Assert.areEqual(queueId('Expert_Review'), c.OwnerId);
  }

  @IsTest
  static void malformedResponseStillSavesReportForReview() {
    Plant_Diagnosis__c record = submitAsVisitor(
      new RoboflowHttpMock(200, '<html>Bad gateway</html>'),
      null
    );

    Assert.areEqual('Failed', record.Status__c);
    Assert.isTrue(record.Needs_Expert_Review__c);
  }

  @IsTest
  static void eachKnownClassMapsToPlantAndCondition() {
    Map<String, List<String>> expected = new Map<String, List<String>>{
      'tomato_early_blight' => new List<String>{ 'Tomato', 'Early Blight' },
      'tomato_late_blight' => new List<String>{ 'Tomato', 'Late Blight' },
      'tomato_healthy' => new List<String>{ 'Tomato', 'Healthy' },
      'potato_early_blight' => new List<String>{ 'Potato', 'Early Blight' },
      'potato_late_blight' => new List<String>{ 'Potato', 'Late Blight' },
      'potato_healthy' => new List<String>{ 'Potato', 'Healthy' }
    };
    for (String className : expected.keySet()) {
      RoboflowClient.Result result = new RoboflowClient.Result();
      result.diagnosis = className;
      result.confidence = 0.9;
      Plant_Diagnosis__c record = new Plant_Diagnosis__c();

      PlantDiagnosisService.applyResult(record, result);

      Assert.areEqual(expected.get(className)[0], record.Plant__c, className);
      Assert.areEqual(
        expected.get(className)[1],
        record.Condition__c,
        className
      );
    }
  }

  @IsTest
  static void classMetadataMatchesPicklistsAndPriorities() {
    // Plant__c and Condition__c are restricted picklists, so a typo in the custom
    // metadata would make every save for that class fail. Catch it here instead.
    Set<String> plants = picklistValues(Plant_Diagnosis__c.Plant__c);
    Set<String> conditions = picklistValues(Plant_Diagnosis__c.Condition__c);
    Map<String, Diagnosis_Class__mdt> classes = Diagnosis_Class__mdt.getAll();

    Assert.areEqual(6, classes.size());
    for (Diagnosis_Class__mdt c : classes.values()) {
      Assert.isTrue(
        plants.contains(c.Plant__c),
        c.DeveloperName + ': ' + c.Plant__c
      );
      Assert.isTrue(
        conditions.contains(c.Condition__c),
        c.DeveloperName + ': ' + c.Condition__c
      );
      Assert.isNotNull(c.Visitor_Message__c, c.DeveloperName);
      Assert.isNotNull(c.Care_Tip__c, c.DeveloperName);
    }
    Assert.areEqual('High', classes.get('tomato_late_blight').Case_Priority__c);
    Assert.areEqual(
      'Medium',
      classes.get('potato_early_blight').Case_Priority__c
    );
    Assert.isNull(
      classes.get('tomato_healthy').Case_Priority__c,
      'Healthy opens no Case'
    );
  }

  @IsTest
  static void rejectsNonImageWithoutCalloutOrSave() {
    RoboflowHttpMock mock = new RoboflowHttpMock(200, '{}');
    Test.setMock(HttpCalloutMock.class, mock);
    try {
      PlantDiagnosisService.submit(
        EncodingUtil.base64Encode(Blob.valueOf('%PDF-1.7')),
        null
      );
      Assert.fail('Expected InvalidImageException');
    } catch (PlantDiagnosisService.InvalidImageException e) {
      Assert.isTrue(e.getMessage().contains('JPEG or PNG'), e.getMessage());
    }
    Assert.areEqual(0, mock.callCount);
    Assert.areEqual(
      0,
      [SELECT COUNT() FROM Plant_Diagnosis__c WITH SYSTEM_MODE]
    );
  }

  @IsTest
  static void rejectsOversizedAndMissingImages() {
    String tooBig =
      JPEG + 'A'.repeat(PlantDiagnosisService.MAX_IMAGE_BYTES * 4 / 3 + 4);
    for (String image : new List<String>{ tooBig, '', null }) {
      try {
        PlantDiagnosisService.validateImage(image);
        Assert.fail('Expected InvalidImageException');
      } catch (PlantDiagnosisService.InvalidImageException e) {
        Assert.isNotNull(e.getMessage());
      }
    }
  }

  @IsTest
  static void acceptsPng() {
    String png = EncodingUtil.base64Encode(
      EncodingUtil.convertFromHex('89504E470D0A1A0A0000')
    );
    Assert.areEqual('png', PlantDiagnosisService.validateImage(png));
  }

  @IsTest
  static void dropsBedValuesThatAreNotSimpleIds() {
    Plant_Diagnosis__c record = submitAsVisitor(
      new RoboflowHttpMock(
        200,
        RoboflowHttpMock.classificationResponse('tomato_healthy', 0.95)
      ),
      '<script>alert(1)</script>'
    );
    Assert.isNull(record.Bed__c);
  }

  private static Set<String> picklistValues(Schema.SObjectField field) {
    Set<String> values = new Set<String>();
    for (Schema.PicklistEntry entry : field.getDescribe().getPicklistValues()) {
      values.add(entry.getValue());
    }
    return values;
  }

  // ---------- Repeat reports for the same bed share one open Case ----------

  /** An earlier, confident report for a bed. The routing flow opens its Case. */
  private static Id earlierReport(String bed, String diagnosis, String condition) {
    Plant_Diagnosis__c earlier = new Plant_Diagnosis__c(
      Status__c = 'Completed',
      Diagnosis__c = diagnosis,
      Plant__c = 'Tomato',
      Condition__c = condition,
      Confidence__c = 95,
      Bed__c = bed
    );
    insert as system earlier;
    Id caseId = reload(earlier.Id).Case__c;
    Assert.isNotNull(caseId, 'The earlier report opened a Case');
    return caseId;
  }

  private static Case caseRecord(Id caseId) {
    return [
      SELECT Priority, Subject, Garden_Bed__c, OwnerId, Report_Count__c, Last_Reported__c, (SELECT CommentBody, IsPublished FROM CaseComments)
      FROM Case
      WHERE Id = :caseId
      WITH SYSTEM_MODE
    ];
  }

  @IsTest
  static void repeatReportJoinsOpenCaseAndRaisesPriority() {
    Id openCase = earlierReport('tomato-row-3', 'tomato_early_blight', 'Early Blight');
    Assert.areEqual('Medium', caseRecord(openCase).Priority);
    Assert.areEqual('tomato-row-3', caseRecord(openCase).Garden_Bed__c, 'New Cases remember their bed');
    Assert.areEqual(1, caseRecord(openCase).Report_Count__c, 'A new Case starts at one report');
    Datetime firstReported = caseRecord(openCase).Last_Reported__c;
    Assert.isNotNull(firstReported);

    Plant_Diagnosis__c record = submitAsVisitor(
      new RoboflowHttpMock(200, RoboflowHttpMock.classificationResponse('tomato_late_blight', 0.97)),
      'tomato-row-3'
    );

    Assert.isNull(record.Error_Message__c, 'Routing should not have failed');
    Assert.areEqual(openCase, record.Case__c, 'Joined the open Case');
    Assert.isTrue(record.Repeat_Report__c);
    Assert.areEqual(1, [SELECT COUNT() FROM Case WITH SYSTEM_MODE], 'No second Case');
    Case c = caseRecord(openCase);
    Assert.areEqual('High', c.Priority, 'Confident late blight raises the priority');
    Assert.areEqual(queueId('Plant_Care_Team'), c.OwnerId, 'Owner unchanged');
    Assert.areEqual(1, c.CaseComments.size());
    Assert.isFalse(c.CaseComments[0].IsPublished, 'Internal note');
    Assert.isTrue(c.CaseComments[0].CommentBody.contains('Tomato Late Blight at 97%'), c.CaseComments[0].CommentBody);
    Assert.isTrue(c.CaseComments[0].CommentBody.contains('Priority raised to High'), c.CaseComments[0].CommentBody);
    Assert.areEqual(2, c.Report_Count__c, 'Repeat report is counted');
    Assert.areEqual('Plant report: Tomato Late Blight at tomato-row-3', c.Subject, 'Subject follows the most urgent result');
    Assert.isTrue(c.Last_Reported__c >= firstReported, 'Last Reported moves forward');
    Assert.isTrue(c.CaseComments[0].CommentBody.contains('now has 2 reports'), c.CaseComments[0].CommentBody);
  }

  @IsTest
  static void uncertainRepeatJoinsWithoutRaisingPriority() {
    Id openCase = earlierReport('tomato-row-3', 'tomato_early_blight', 'Early Blight');

    Plant_Diagnosis__c record = submitAsVisitor(
      new RoboflowHttpMock(200, RoboflowHttpMock.classificationResponse('tomato_late_blight', 0.5)),
      'tomato-row-3'
    );

    Assert.isTrue(record.Needs_Expert_Review__c);
    Assert.areEqual(openCase, record.Case__c);
    Assert.isTrue(record.Repeat_Report__c);
    Case c = caseRecord(openCase);
    Assert.areEqual('Medium', c.Priority, 'An uncertain result never raises priority');
    Assert.isTrue(c.CaseComments[0].CommentBody.contains('(uncertain)'), c.CaseComments[0].CommentBody);
    Assert.isFalse(c.CaseComments[0].CommentBody.contains('Priority raised'), c.CaseComments[0].CommentBody);
    Assert.areEqual(2, c.Report_Count__c, 'Uncertain repeats still count');
    Assert.areEqual('Plant report: Tomato Early Blight at tomato-row-3', c.Subject, 'An uncertain result never retitles the Case');
  }

  @IsTest
  static void caseOpenedBeforeCountingStartsFromOne() {
    Id openCase = earlierReport('tomato-row-3', 'tomato_early_blight', 'Early Blight');
    // Cases opened before Number of Reports existed have it blank.
    update as system new Case(Id = openCase, Report_Count__c = null, Last_Reported__c = null);

    submitAsVisitor(
      new RoboflowHttpMock(200, RoboflowHttpMock.classificationResponse('tomato_early_blight', 0.95)),
      'tomato-row-3'
    );

    Case c = caseRecord(openCase);
    Assert.areEqual(2, c.Report_Count__c, 'Blank counts as the first report');
    Assert.isNotNull(c.Last_Reported__c);
  }

  @IsTest
  static void lessUrgentRepeatKeepsHigherPriority() {
    Id openCase = earlierReport('tomato-row-3', 'tomato_late_blight', 'Late Blight');

    Plant_Diagnosis__c record = submitAsVisitor(
      new RoboflowHttpMock(200, RoboflowHttpMock.classificationResponse('tomato_early_blight', 0.95)),
      'tomato-row-3'
    );

    Assert.areEqual(openCase, record.Case__c);
    Assert.areEqual('High', caseRecord(openCase).Priority, 'Never lowered');
    Assert.areEqual('Plant report: Tomato Late Blight at tomato-row-3', caseRecord(openCase).Subject, 'A less urgent result keeps the subject');
  }

  @IsTest
  static void closedCaseIsNotReused() {
    Id closedCase = earlierReport('tomato-row-3', 'tomato_early_blight', 'Early Blight');
    update as system new Case(Id = closedCase, Status = 'Closed');

    Plant_Diagnosis__c record = submitAsVisitor(
      new RoboflowHttpMock(200, RoboflowHttpMock.classificationResponse('tomato_early_blight', 0.95)),
      'tomato-row-3'
    );

    Assert.areNotEqual(closedCase, record.Case__c, 'Blight that comes back opens a new Case');
    Assert.isFalse(record.Repeat_Report__c);
    assertCase(record, 'Plant_Care_Team', 'Medium');
  }

  @IsTest
  static void otherBedsAndMissingBedsGetTheirOwnCase() {
    Id otherBed = earlierReport('potato-bed-2', 'tomato_early_blight', 'Early Blight');

    Plant_Diagnosis__c sameClassOtherBed = submitAsVisitor(
      new RoboflowHttpMock(200, RoboflowHttpMock.classificationResponse('tomato_early_blight', 0.95)),
      'tomato-row-3'
    );
    Assert.areNotEqual(otherBed, sameClassOtherBed.Case__c);
    Assert.isFalse(sameClassOtherBed.Repeat_Report__c);

    // Reports without a bed can't be grouped: each opens its own Case.
    Plant_Diagnosis__c noBed1 = new Plant_Diagnosis__c(
      Status__c = 'Completed', Diagnosis__c = 'tomato_early_blight', Plant__c = 'Tomato',
      Condition__c = 'Early Blight', Confidence__c = 95
    );
    Plant_Diagnosis__c noBed2 = noBed1.clone();
    insert as system new List<Plant_Diagnosis__c>{ noBed1, noBed2 };
    Assert.areNotEqual(reload(noBed1.Id).Case__c, reload(noBed2.Id).Case__c);
    Assert.areEqual(4, [SELECT COUNT() FROM Case WITH SYSTEM_MODE]);
  }
}
