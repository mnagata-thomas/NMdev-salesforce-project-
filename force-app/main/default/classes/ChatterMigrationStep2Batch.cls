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

      List<FeedAttachment> newAttachments = new List<FeedAttachment>();
      // R1: newAttachments と同じ順で元レコードを保持する。
      // 既存コードは失敗時に oldAttachments[i] を参照していたが、
      // マッピングが無い添付を continue でスキップしているため添字がずれる。
      List<FeedAttachment> newAttachmentSources = new List<FeedAttachment>();

      for (FeedAttachment oldAtt : oldAttachments) {
        Id newEntityId = allOldToNewEntityMap.get(oldAtt.FeedEntityId);
        if (newEntityId == null) {
          System.debug('No mapping for FeedEntityId: ' + oldAtt.FeedEntityId);
          continue;
        }

        FeedAttachment newAtt = new FeedAttachment();
        newAtt.FeedEntityId = newEntityId;
        newAtt.RecordId = oldAtt.RecordId;
        newAtt.Title = oldAtt.Title;
        newAtt.Type = oldAtt.Type;
        newAtt.Value = oldAtt.Value;
        newAttachments.add(newAtt);
        newAttachmentSources.add(oldAtt);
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
}
