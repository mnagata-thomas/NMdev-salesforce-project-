/**
 * ChatterMigrationStep2Batch
 *
 * 【Step2】Step1で作成したログを元に、旧FeedItemに紐づく
 * FeedComment（階層構造維持、CreatedById/CreatedDate維持）と
 * FeedAttachment（FeedItem・FeedComment両方）を
 * 新FeedItemに紐づけて再作成する。
 * 完了後、Step3Batchを自動起動する。
 *
 * 【R1】失敗を Database.Stateful で溜め、finish で1通だけ通知する。
 * scope が移行ログそのものなので、失敗理由は既存のログ更新に相乗りして
 * MigrationError__c に記録する（DMLは増えない）。
 */
public class ChatterMigrationStep2Batch implements Database.Batchable<SObject>, Database.Stateful {
  private Set<Id> sourceAccountIds;

  // === R1: 通知用のフェーズ名 ===
  private static final String PHASE = 'Step2（コメント・添付の移行）';

  // === R1: エラー集計（共有ヘルパー / Database.Stateful でチャンクを跨いで保持する） ===
  private ChatterMigrationNotifier.Collector errors = new ChatterMigrationNotifier.Collector();

  public ChatterMigrationStep2Batch(Set<Id> sourceAccountIds) {
    this.sourceAccountIds = sourceAccountIds;
  }

  /**
   * start: Step1完了済み かつ Step2未完了のログを取得
   */
  public Database.QueryLocator start(Database.BatchableContext bc) {
    return Database.getQueryLocator(
      [
        SELECT
          Id,
          FeedItemId__c,
          NewFeedItemId__c,
          SourceAccount__c,
          TargetAccount__c,
          MigrationError__c
        FROM ChatterMigrationLog__c
        WHERE
          SourceAccount__c IN :sourceAccountIds
          AND Step1Complete__c = TRUE
          AND Step2Complete__c = FALSE
          AND RolledBack__c = FALSE
      ]
    );
  }

  /**
   * execute: FeedComment・FeedAttachmentを移行する
   */
  public void execute(
    Database.BatchableContext bc,
    List<ChatterMigrationLog__c> scope
  ) {
    // ===== 旧→新 FeedItem マッピング =====
    Map<Id, Id> oldToNewFeedItemMap = new Map<Id, Id>();
    Set<Id> oldFeedItemIds = new Set<Id>();
    // R1: 移行元取引先の解決用（旧FeedItemId → SourceAccount__c）
    Map<Id, Id> sourceAccountByOldFeedItemId = new Map<Id, Id>();

    for (ChatterMigrationLog__c log : scope) {
      Id oldId = (Id) log.FeedItemId__c;
      Id newId = (Id) log.NewFeedItemId__c;
      oldToNewFeedItemMap.put(oldId, newId);
      oldFeedItemIds.add(oldId);
      sourceAccountByOldFeedItemId.put(oldId, log.SourceAccount__c);
    }

    // ==========================================================
    // 1. FeedComment 移行（階層構造維持、DML方式）
    // ==========================================================

    List<FeedComment> allOldComments = [
      SELECT
        Id,
        FeedItemId,
        CommentBody,
        CommentType,
        IsRichText,
        ThreadParentId,
        ThreadLevel,
        RelatedRecordId,
        CreatedById,
        CreatedDate
      FROM FeedComment
      WHERE FeedItemId IN :oldFeedItemIds
      ORDER BY ThreadLevel ASC, CreatedDate ASC
    ];

    // トップレベル（ThreadLevel=0 or null）と返信に分離
    List<FeedComment> topLevelOld = new List<FeedComment>();
    List<FeedComment> replyLevelOld = new List<FeedComment>();

    for (FeedComment oldCom : allOldComments) {
      if (oldCom.ThreadLevel == null || oldCom.ThreadLevel == 0) {
        topLevelOld.add(oldCom);
      } else {
        replyLevelOld.add(oldCom);
      }
    }

    // 旧CommentId → 新CommentId マッピング
    Map<Id, Id> oldToNewCommentMap = new Map<Id, Id>();

    // --- トップレベルコメント挿入 ---
    if (!topLevelOld.isEmpty()) {
      List<FeedComment> newTopComments = new List<FeedComment>();
      List<FeedComment> topOldOrdered = new List<FeedComment>();

      for (FeedComment oldCom : topLevelOld) {
        Id newFeedItemId = oldToNewFeedItemMap.get(oldCom.FeedItemId);
        if (newFeedItemId == null)
          continue;

        FeedComment newCom = new FeedComment();
        newCom.FeedItemId = newFeedItemId;
        newCom.CommentBody = oldCom.CommentBody;
        newCom.IsRichText = oldCom.IsRichText;
        newCom.RelatedRecordId = oldCom.RelatedRecordId;
        newCom.CreatedById = oldCom.CreatedById;
        newCom.CreatedDate = oldCom.CreatedDate;

        newTopComments.add(newCom);
        topOldOrdered.add(oldCom);
      }

      if (!newTopComments.isEmpty()) {
        List<Database.SaveResult> results = Database.insert(
          newTopComments,
          false
        );
        for (Integer i = 0; i < results.size(); i++) {
          if (results[i].isSuccess()) {
            oldToNewCommentMap.put(topOldOrdered[i].Id, results[i].getId());
          } else {
            // R1
            errors.record(
              'コメント（トップレベル）の作成失敗: ' +
              results[i].getErrors()[0].getMessage(),
              sourceAccountByOldFeedItemId.get(topOldOrdered[i].FeedItemId),
              String.valueOf(topOldOrdered[i].FeedItemId)
            );
          }
        }
      }
    }

    // --- 返信コメント挿入（ThreadParentIdを新IDに差し替え）---
    if (!replyLevelOld.isEmpty()) {
      List<FeedComment> newReplyComments = new List<FeedComment>();
      List<FeedComment> replyOldOrdered = new List<FeedComment>();

      for (FeedComment oldCom : replyLevelOld) {
        Id newFeedItemId = oldToNewFeedItemMap.get(oldCom.FeedItemId);
        Id newThreadParentId = oldToNewCommentMap.get(oldCom.ThreadParentId);
        if (newFeedItemId == null)
          continue;

        FeedComment newCom = new FeedComment();
        newCom.FeedItemId = newFeedItemId;
        newCom.CommentBody = oldCom.CommentBody;
        newCom.IsRichText = oldCom.IsRichText;
        newCom.RelatedRecordId = oldCom.RelatedRecordId;
        newCom.CreatedById = oldCom.CreatedById;
        newCom.CreatedDate = oldCom.CreatedDate;

        // 階層構造を維持
        if (newThreadParentId != null) {
          newCom.ThreadParentId = newThreadParentId;
        }

        newReplyComments.add(newCom);
        replyOldOrdered.add(oldCom);
      }

      if (!newReplyComments.isEmpty()) {
        List<Database.SaveResult> results = Database.insert(
          newReplyComments,
          false
        );
        for (Integer i = 0; i < results.size(); i++) {
          if (results[i].isSuccess()) {
            oldToNewCommentMap.put(replyOldOrdered[i].Id, results[i].getId());
          } else {
            // R1
            errors.record(
              'コメント（返信）の作成失敗: ' +
              results[i].getErrors()[0].getMessage(),
              sourceAccountByOldFeedItemId.get(replyOldOrdered[i].FeedItemId),
              String.valueOf(replyOldOrdered[i].FeedItemId)
            );
          }
        }
      }
    }

    // ==========================================================
    // 2. FeedAttachment 移行（FeedItem + FeedComment両方対象）
    // ==========================================================

    // 全旧EntityIdを収集（FeedItem + FeedComment）
    Set<Id> allOldEntityIds = new Set<Id>();
    allOldEntityIds.addAll(oldFeedItemIds);
    // R1: 添付の失敗を旧FeedItem単位に集約するための逆引き
    Map<Id, Id> entityToOldFeedItemId = new Map<Id, Id>();
    for (Id oldFi : oldFeedItemIds) {
      entityToOldFeedItemId.put(oldFi, oldFi);
    }
    for (FeedComment oldCom : allOldComments) {
      allOldEntityIds.add(oldCom.Id);
      entityToOldFeedItemId.put(oldCom.Id, oldCom.FeedItemId);
    }

    List<FeedAttachment> oldAttachments = [
      SELECT Id, FeedEntityId, RecordId, Title, Type, Value
      FROM FeedAttachment
      WHERE FeedEntityId IN :allOldEntityIds
    ];

    if (!oldAttachments.isEmpty()) {
      // 旧EntityId → 新EntityId の統合マッピング
      Map<Id, Id> allOldToNewEntityMap = new Map<Id, Id>();
      allOldToNewEntityMap.putAll(oldToNewFeedItemMap); // FeedItem用
      allOldToNewEntityMap.putAll(oldToNewCommentMap); // FeedComment用

      // R3-b: コピー対象の組み立てを切り出した。
      // InlineImage を除外する判断をテストできるようにするため
      //（FeedAttachment は Type = 'InlineImage' で insert できないので、
      //  テストクラスからその状態を DB に作ることができない。
      //  メモリ上の sObject を渡して検証する）。
      AttachmentCopyPlan plan = buildAttachmentCopyPlan(
        oldAttachments,
        allOldToNewEntityMap
      );
      List<FeedAttachment> newAttachments = plan.toInsert;
      List<FeedAttachment> newAttachmentSources = plan.sources;

      if (plan.skippedInlineImage > 0) {
        // 通知にもログ項目にも載せない。**対処できない失敗ではなく、
        // 意図的にコピーしない設計判断**なので、エラーとして扱わない。
        // ただし後から「なぜ添付レコードが無いのか」を追えるように件数は残す。
        System.debug(
          LoggingLevel.INFO,
          '=== インライン画像の添付 ' +
            plan.skippedInlineImage +
            ' 件はコピーしない（本文と一緒に移行され、プラットフォームが' +
            'FeedAttachment を自動生成するため） ==='
        );
      }

      if (!newAttachments.isEmpty()) {
        List<Database.SaveResult> results = Database.insert(
          newAttachments,
          false
        );
        for (Integer i = 0; i < results.size(); i++) {
          if (!results[i].isSuccess()) {
            // R1
            Id attOldFi = entityToOldFeedItemId.get(
              newAttachmentSources[i].FeedEntityId
            );
            errors.record(
              '添付の作成失敗: ' + results[i].getErrors()[0].getMessage(),
              sourceAccountByOldFeedItemId.get(attOldFi),
              String.valueOf(attOldFi)
            );
          }
        }
      }
    }

    // ===== ログ更新（partial success 許可で1件失敗による全件ロールバックを防止）=====
    // 注: Event.ChatterId__c / WhatId / Destination__c の付け替えは
    // ChatterMigrationStep1_5Batch が担当する（Step1 と Step2 の間で実施）。
    // R1: 失敗理由をこの更新に相乗りさせる（DMLは増やさない）。
    // Step2Complete__c は既存挙動のまま true にする（R1では挙動を変えない）。
    for (ChatterMigrationLog__c log : scope) {
      log.Step2Complete__c = true;
      String oldFi = String.valueOf((Id) log.FeedItemId__c);
      if (errors.has(oldFi)) {
        // Text(255) なので必ず切り詰める
        log.MigrationError__c = (PHASE +
          ' 失敗: ' +
          errors.errorFor(oldFi))
          .abbreviate(255);
      }
    }
    List<Database.SaveResult> logResults = Database.update(scope, false);
    for (Integer i = 0; i < logResults.size(); i++) {
      if (!logResults[i].isSuccess()) {
        // R1: ログ自体が更新できていないので記録先はメール通知のみ
        errors.record(
          '移行ログの更新失敗: ' + logResults[i].getErrors()[0].getMessage(),
          scope[i].SourceAccount__c
        );
      }
    }
  }

  /**
   * finish: Step2完了 → Step3Batchを自動起動。
   * 失敗してもSchedulerのセルフヒーリングで次サイクルに拾われるので例外は握りつぶす。
   */
  public void finish(Database.BatchableContext bc) {
    System.debug('=== Step2 完了 → Step3 起動 ===');
    try {
      Database.executeBatch(
        new ChatterMigrationStep3Batch(sourceAccountIds),
        200
      );
    } catch (Exception e) {
      System.debug(
        'Step3 起動失敗（Schedulerが次回拾います）: ' + e.getMessage()
      );
    }

    // === R1: 失敗があればここで1通だけ通知する（0件なら無音） ===
    ChatterMigrationNotifier.notifyIfAny(PHASE, errors);
  }

  // ------------------------------------------------------------------
  // R3-b: 添付コピーの組み立て
  // ------------------------------------------------------------------

  /**
   * コピーできない添付種別。
   *
   * 【InlineImage を除外する理由（2026-09-01 実測で確定）】
   *  Type = 'InlineImage' の FeedAttachment は Salesforce の制約により
   *  API から作成・更新・削除できない。**試みると必ず失敗する。**
   *  一方、インライン画像はコメント／投稿の本文（CommentBody・Body と
   *  IsRichText）と一緒に移行され、**プラットフォームが本文の参照から
   *  FeedAttachment を自動生成する。**
   *  `NMfeed.dev` の移行済み216件を実測したところ、Apex では作成できない
   *  はずの InlineImage が移行先に15件存在した（親4件）。
   *  つまりここでのコピーは**重複した無駄な処理**であり、
   *  やめても移行される内容は一切変わらない。消えるのは
   *  移行ログの MigrationError__c と通知メールだけである。
   *
   *  **Content（ファイル添付）と Link は従来どおりコピーする。**
   *  これらは insert できるので、除外すると実際に移行されなくなる。
   */
  @TestVisible
  private static final String TYPE_INLINE_IMAGE = 'InlineImage';

  /** buildAttachmentCopyPlan の戻り値 */
  @TestVisible
  private class AttachmentCopyPlan {
    /** insert する新規添付 */
    public List<FeedAttachment> toInsert = new List<FeedAttachment>();
    /**
     * toInsert と**同じ順**の元レコード。
     * 失敗時に対応する旧添付を引くために持つ。
     * （旧実装は oldAttachments[i] を見ていたが、スキップで添字がずれていた）
     */
    public List<FeedAttachment> sources = new List<FeedAttachment>();
    /** 意図的にコピーしなかったインライン画像の件数 */
    public Integer skippedInlineImage = 0;
    /** 新旧のマッピングが取れずにコピーできなかった件数 */
    public Integer skippedNoMapping = 0;
  }

  /**
   * 旧添付から「実際に insert するもの」を組み立てる。
   *
   * @param oldAttachments 旧側の添付
   * @param oldToNewEntityMap 旧EntityId → 新EntityId
   */
  @TestVisible
  private static AttachmentCopyPlan buildAttachmentCopyPlan(
    List<FeedAttachment> oldAttachments,
    Map<Id, Id> oldToNewEntityMap
  ) {
    AttachmentCopyPlan plan = new AttachmentCopyPlan();
    if (oldAttachments == null) {
      return plan;
    }

    for (FeedAttachment oldAtt : oldAttachments) {
      // インライン画像は本文と一緒に移るのでコピーしない（理由は上記）
      if (TYPE_INLINE_IMAGE.equals(String.valueOf(oldAtt.Type))) {
        plan.skippedInlineImage++;
        continue;
      }

      Id newEntityId = oldToNewEntityMap == null
        ? null
        : oldToNewEntityMap.get(oldAtt.FeedEntityId);
      if (newEntityId == null) {
        plan.skippedNoMapping++;
        System.debug('No mapping for FeedEntityId: ' + oldAtt.FeedEntityId);
        continue;
      }

      FeedAttachment newAtt = new FeedAttachment();
      newAtt.FeedEntityId = newEntityId;
      newAtt.RecordId = oldAtt.RecordId;
      newAtt.Title = oldAtt.Title;
      newAtt.Type = oldAtt.Type;
      newAtt.Value = oldAtt.Value;
      plan.toInsert.add(newAtt);
      plan.sources.add(oldAtt);
    }
    return plan;
  }
}
