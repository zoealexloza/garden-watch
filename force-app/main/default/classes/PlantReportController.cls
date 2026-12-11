/**
 * Server side of the Garden Watch report page (gardenWatchReport LWC). Called by the
 * Experience Cloud guest user.
 *
 * Its only job is to turn a saved Plant_Diagnosis__c into a short result the visitor
 * can read. Validation, the Roboflow callout and saving live in PlantDiagnosisService.
 * Visitors never see internal error details: those are logged and kept on the record.
 *
 * "with sharing" is enough here: this class reads only custom metadata and the record
 * the service hands back, so it needs no access of its own.
 */
public with sharing class PlantReportController {
  @TestVisible
  private static final String OUTCOME_DIAGNOSED = 'diagnosed';
  @TestVisible
  private static final String OUTCOME_REVIEW = 'review';
  @TestVisible
  private static final String OUTCOME_FAILED = 'failed';
  /** Used when the report joined a Case already open for the same bed. */
  @TestVisible
  private static final String ALREADY_KNOWN = 'Our plant team already knows about a problem here and will check it soon. Your photo has been added to their report.';

  @TestVisible
  private static final String GENERIC_ERROR = 'Sorry, something went wrong sending your report. Please try again in a moment.';

  /**
   * @param imageBase64 the resized photo, base64 without a data: prefix
   * @param bed         bed id from the QR code link, may be blank
   */
  @AuraEnabled
  public static ReportResult submitReport(String imageBase64, String bed) {
    Plant_Diagnosis__c record;
    try {
      record = PlantDiagnosisService.submit(imageBase64, bed);
    } catch (PlantDiagnosisService.InvalidImageException e) {
      throw visitorError(e.getMessage());
    } catch (PlantDiagnosisService.TooManyReportsException e) {
      throw visitorError(e.getMessage());
    } catch (Exception e) {
      // Something unexpected, e.g. the save itself failed. Log it; tell the visitor little.
      System.debug(
        LoggingLevel.ERROR,
        'Garden Watch report failed: ' +
          e.getMessage() +
          '\n' +
          e.getStackTraceString()
      );
      throw visitorError(GENERIC_ERROR);
    }
    return toResult(record);
  }

  @TestVisible
  private static ReportResult toResult(Plant_Diagnosis__c record) {
    ReportResult result = new ReportResult();
    result.staffNotified = record.Case__c != null;
    // Several visitors may report the same bed; their reports share one Case.
    Boolean alreadyKnown = record.Repeat_Report__c == true;
    Diagnosis_Class__mdt diagnosisClass = String.isBlank(record.Diagnosis__c)
      ? null
      : Diagnosis_Class__mdt.getAll().get(record.Diagnosis__c);

    if (record.Status__c == 'Failed') {
      result.outcome = OUTCOME_FAILED;
      result.title = 'Thanks for your report';
      result.message = alreadyKnown
        ? 'We couldn\'t check this photo automatically. ' + ALREADY_KNOWN
        : result.staffNotified
            ? 'We couldn\'t check this photo automatically, so one of our plant experts will take a look.'
            : 'We couldn\'t check this photo automatically, but your report has been saved.';
      return result;
    }

    // Both outcomes below show what the model saw, so the visitor learns something.
    result.diagnosisLabel = diagnosisClass?.MasterLabel;
    result.confidence = record.Confidence__c;

    if (record.Needs_Expert_Review__c) {
      // Low confidence or an unrecognised class: don't present a guess as a diagnosis.
      result.outcome = OUTCOME_REVIEW;
      result.title = 'Thanks, we\'ll take a closer look';
      result.message = alreadyKnown
        ? 'Our model isn\'t sure about this one. ' + ALREADY_KNOWN
        : result.staffNotified
            ? 'Our model isn\'t sure about this one, so we\'ve asked a plant expert to check it.'
            : 'Our model isn\'t sure about this one. Your report has been saved for our plant team.';
      return result;
    }

    result.outcome = OUTCOME_DIAGNOSED;
    result.title = result.diagnosisLabel;
    result.careTip = record.Care_Tip__c;
    Boolean expectsCase = diagnosisClass.Case_Priority__c != null;
    // The class message for blight says staff were notified; only use it if that is true.
    if (alreadyKnown) {
      result.message = 'Thanks! ' + ALREADY_KNOWN;
    } else {
      result.message = (expectsCase && !result.staffNotified)
        ? 'Thanks! Your report has been saved for our plant team.'
        : diagnosisClass.Visitor_Message__c;
    }
    return result;
  }

  private static AuraHandledException visitorError(String message) {
    AuraHandledException e = new AuraHandledException(message);
    e.setMessage(message); // so tests (and logs) see the real text
    return e;
  }

  /** What the report page shows. Plain text only; the page escapes it. */
  public class ReportResult {
    /** diagnosed, review or failed */
    @AuraEnabled
    public String outcome;
    @AuraEnabled
    public String title;
    @AuraEnabled
    public String message;
    /** e.g. "Tomato Early Blight"; blank for an unrecognised class */
    @AuraEnabled
    public String diagnosisLabel;
    /** Model confidence as a percent, e.g. 97.5 */
    @AuraEnabled
    public Decimal confidence;
    /** Only for a confident diagnosis */
    @AuraEnabled
    public String careTip;
    /** True when a Case was opened for staff, or the report joined one already open */
    @AuraEnabled
    public Boolean staffNotified;
  }
}
