/**
 * Diagnoses one leaf photo reported from the Garden Watch site and saves the report.
 *
 * Order matters: the Roboflow callout happens first and all DML after it, because Apex
 * does not allow a callout once there is uncommitted DML in the transaction. Running
 * synchronously lets the report page show the visitor their result straight away.
 *
 * Every valid report is saved, even when the callout fails. A failed report has
 * Status = Failed, which makes Needs_Expert_Review__c true, so a person still sees it.
 *
 * Sharing: "without sharing" and system-mode DML are deliberate. The caller is usually
 * the site guest user, who is given no object access at all (see the Plant Health Guest
 * permission set). This class is the only way in, and it validates its input first.
 * Salesforce assigns guest-created records to the site's default owner.
 */
public without sharing class PlantDiagnosisService {
  public static final String WORKFLOW = 'Plant_Health';

  /** Decoded size limit. The page resizes to ~512 px first, which is ~50-150 KB as JPEG. */
  @TestVisible
  private static final Integer MAX_IMAGE_BYTES = 1024 * 1024;

  /** Base64 of the first bytes of each allowed file type. Checks the content, not the file name. */
  private static final Map<String, String> SIGNATURE_TO_EXTENSION = new Map<String, String>{
    '/9j/' => 'jpg', // JPEG: FF D8 FF
    'iVBORw0KGgo' => 'png' // PNG: 89 50 4E 47 0D 0A 1A 0A
  };

  private static final Pattern BED_PATTERN = Pattern.compile(
    '^[A-Za-z0-9_-]{1,80}$'
  );
  private static final Integer TEXT_MAX = 5000;
  private static final Integer RAW_RESPONSE_MAX = 131072;

  /**
   * @param imageBase64 JPEG or PNG, base64 encoded, at most MAX_IMAGE_BYTES once decoded
   * @param bed         bed id from the QR code link; anything not matching BED_PATTERN is dropped
   * @return the saved record, with the photo attached as a File
   * @throws InvalidImageException before any callout or DML if the image is missing, too big or not JPEG/PNG
   * @throws TooManyReportsException if the workflow's hourly cap has been reached
   */
  public static Plant_Diagnosis__c submit(String imageBase64, String bed) {
    String extension = validateImage(imageBase64);
    checkHourlyLimit();

    Plant_Diagnosis__c record = new Plant_Diagnosis__c(Bed__c = cleanBed(bed));
    try {
      applyResult(record, new RoboflowClient(WORKFLOW).diagnose(imageBase64));
    } catch (Exception e) {
      // Timeouts (CalloutException), HTTP errors, bad JSON, missing settings: the
      // report is still saved for a person to review, and the cause is logged.
      record.Status__c = 'Failed';
      record.Error_Message__c = (e.getTypeName() +
        ': ' +
        e.getMessage())
        .left(TEXT_MAX);
      System.debug(
        LoggingLevel.ERROR,
        'Plant diagnosis failed: ' + e.getMessage()
      );
    }

    insert as system record;
    // The photo lives only on the diagnosis: the guest user can't share a File with a
    // second record, so the Case description points staff to the diagnosis instead.
    insert as system new ContentVersion(
      Title = 'Leaf photo ' + System.now().format('yyyy-MM-dd HH:mm'),
      PathOnClient = 'leaf.' + extension,
      VersionData = EncodingUtil.base64Decode(imageBase64),
      FirstPublishLocationId = record.Id // attaches the File to the record
    );

    // The Plant Diagnosis Case Routing flow ran during the insert. Re-read so the
    // caller knows whether a Case was opened (or the report joined an open Case for
    // the same bed) and can word the visitor message.
    return [
      SELECT
        Id,
        Status__c,
        Diagnosis__c,
        Plant__c,
        Condition__c,
        Confidence__c,
        Care_Tip__c,
        Bed__c,
        Needs_Expert_Review__c,
        Case__c,
        Repeat_Report__c
      FROM Plant_Diagnosis__c
      WHERE Id = :record.Id
      WITH SYSTEM_MODE
    ];
  }

  /** Copies the model's answer onto the record and looks up what the class means. */
  @TestVisible
  private static void applyResult(
    Plant_Diagnosis__c record,
    RoboflowClient.Result result
  ) {
    record.Status__c = 'Completed';
    record.Diagnosis__c = result.diagnosis.left(255);
    // Percent fields store 97.5 for 97.5%; Roboflow returns 0.975.
    record.Confidence__c = (result.confidence * 100).setScale(2);
    record.Raw_Response__c = result.rawResponse?.left(RAW_RESPONSE_MAX);

    // An unrecognised class leaves Plant and Condition blank, which flags the
    // record for expert review instead of failing.
    Diagnosis_Class__mdt diagnosisClass = Diagnosis_Class__mdt.getAll()
      .get(result.diagnosis);
    if (diagnosisClass != null) {
      record.Plant__c = diagnosisClass.Plant__c;
      record.Condition__c = diagnosisClass.Condition__c;
      // Copied, not looked up later, so the record shows the tip the visitor saw.
      record.Care_Tip__c = diagnosisClass.Care_Tip__c?.left(TEXT_MAX);
    }
  }

  /** @return the file extension for the image type */
  @TestVisible
  private static String validateImage(String imageBase64) {
    if (String.isBlank(imageBase64)) {
      throw new InvalidImageException('No photo was received.');
    }
    // Every 4 base64 characters hold 3 bytes.
    if ((imageBase64.length() / 4) * 3 > MAX_IMAGE_BYTES) {
      throw new InvalidImageException('The photo is too large.');
    }
    for (String signature : SIGNATURE_TO_EXTENSION.keySet()) {
      if (imageBase64.startsWith(signature)) {
        return SIGNATURE_TO_EXTENSION.get(signature);
      }
    }
    throw new InvalidImageException('The photo must be a JPEG or PNG.');
  }

  /**
   * Site-wide cap, not per visitor: every visitor shares the one guest user, so there
   * is no identity to throttle by. The report page adds a per-browser cooldown.
   * Counts all reports, which needs this class's without sharing: the guest can't see any.
   */
  private static void checkHourlyLimit() {
    Decimal maxPerHour = RoboflowClient.getSettings(WORKFLOW)
      ?.Max_Requests_Per_Hour__c;
    if (maxPerHour == null) {
      return;
    }
    Datetime oneHourAgo = System.now().addHours(-1);
    Integer lastHour = [
      SELECT COUNT()
      FROM Plant_Diagnosis__c
      WHERE CreatedDate >= :oneHourAgo
      WITH SYSTEM_MODE
    ];
    if (lastHour >= maxPerHour) {
      throw new TooManyReportsException(
        'We are receiving a lot of reports right now. Please try again in a little while.'
      );
    }
  }

  private static String cleanBed(String bed) {
    String trimmed = bed?.trim();
    return trimmed != null && BED_PATTERN.matcher(trimmed).matches()
      ? trimmed
      : null;
  }

  /** Thrown for input the visitor can fix; the message is safe to show them. */
  public class InvalidImageException extends Exception {
  }

  /** Thrown when the hourly cap is reached; the message is safe to show visitors. */
  public class TooManyReportsException extends Exception {
  }
}
