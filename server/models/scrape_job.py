"""ScrapeJob model for tracking batch scraping progress."""

from __future__ import annotations

import enum
from datetime import datetime

from sqlalchemy import JSON, Column, DateTime, Enum, ForeignKey, Integer, String, Text

from database import Base


class JobStatus(str, enum.Enum):
    PENDING = "pending"
    RUNNING = "running"
    STOPPING = "stopping"
    CANCELLED = "cancelled"
    COMPLETED = "completed"
    FAILED = "failed"


ACTIVE_SCRAPE = (JobStatus.PENDING, JobStatus.RUNNING, JobStatus.STOPPING)


class ScrapeJob(Base):
    __tablename__ = "scrape_jobs"

    id = Column(Integer, primary_key=True, autoincrement=True)
    status = Column(Enum(JobStatus), default=JobStatus.PENDING)
    total_games = Column(Integer, default=0)
    processed_games = Column(Integer, default=0)
    successful_games = Column(Integer, default=0)
    completed_games = Column(Integer, default=0)
    failed_games = Column(Integer, default=0)
    partial_games = Column(Integer, default=0, nullable=False)
    skipped_games = Column(Integer, default=0, nullable=False)
    request = Column(JSON, nullable=True)
    current_game_id = Column(Integer, nullable=True)
    current_game = Column(String(512), nullable=True)
    current_source = Column(String(64), nullable=True)
    current_query = Column(String(512), nullable=True)
    current_stage = Column(String(64), nullable=True)
    last_error = Column(Text, nullable=True)
    log = Column(Text, default="")
    heartbeat_at = Column(DateTime, nullable=True)
    started_at = Column(DateTime, nullable=True)
    updated_at = Column(DateTime, default=datetime.utcnow, onupdate=datetime.utcnow)
    created_at = Column(DateTime, default=datetime.utcnow)


class ScrapeItem(Base):
    __tablename__ = 'scrape_items'

    job_id = Column(Integer, ForeignKey('scrape_jobs.id', ondelete='CASCADE'), primary_key=True)
    game_id = Column(Integer, primary_key=True)
    game_name = Column(String(512), nullable=False)
    status = Column(String(32), nullable=False)
    sources = Column(JSON, nullable=False, default=list)
    fields = Column(JSON, nullable=False, default=list)
    message = Column(Text, nullable=False)
    created_at = Column(DateTime, default=datetime.utcnow)
